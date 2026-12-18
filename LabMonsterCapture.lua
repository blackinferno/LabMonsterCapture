-- LabMonsterCapture.lua (REFramework / Street Fighter 6)
-- Ground-up capture for Lab Monster: single-file replay output, dashboard decodes.
-- Replay/training only. No live-match capture, no offline player, no raw dumps.
-- Output (under reframework/data; folders editable per tab, remembered):
--   Replay tab:   labmonster_capture/replays/replay_<ID>.json
--   Training tab: labmonster_capture/combos/combos_<character>_<timestamp>.json
--   config.json + batch_log.json stay in labmonster_capture/ (fixed base).
-- Mechanisms adapted from ReplayStateCapture.lua (Offline Replay Vault):
-- BattleFlow.UpdateFrameEnd capture, compact column encoder, favorites key-injection batch.
-- Hitboxes are always captured: per-frame collision bounds as relative
-- milliunits (schema v3), no checkbox. Raw rectangle samples stay a separate
-- debug-only config flag because they make replay files very large.
-- Recapture overwrites the replay file: comments/favorite/review/video saved
-- in the old file are lost. The pre-round demo is skippable; the intro is not
-- and accepts no replay control. During batch capture only a rewind stops
-- the batch (and discards that capture); other manual keys are fine.

local cfg = {
    enabled = true,
    replay_dir = "labmonster_capture/replays/",
    combo_dir = "labmonster_capture/combos/",
    skip_intro = true,          -- skip pre-round demo (config key kept; intro itself is not skippable)
    skip_end = true,
    speed = true,               -- max speed during capture (W presses, measured)
    overwrite = false,          -- batch recaptures already-captured favorites too
    hitbox_raw_test = false,    -- debug only: raw rectangle samples; makes files very large
    fav_keys = { down = "S", confirm = "F", speed = "W", pause = "Escape", up = "W", skip = "Tab" },
}
local BASE_DIR = "labmonster_capture/" -- config.json + batch_log.json (fixed)
local DEFAULT_REPLAY_DIR = BASE_DIR .. "replays/"
local DEFAULT_COMBO_DIR = BASE_DIR .. "combos/"
local state = {
    status = "waiting for a battle...", error = nil, in_replay = false,
    capturing = false, session = nil, last_key = nil, last_fight_st = nil,
    files = {}, replay_meta = {}, last_online_id = nil, online_seq = 0,
    capture_skipped = false, user_control = false, post_match_skip = false, hooks = {},
    last_stage_timer = nil, demo_down = false, current_round = 0,
    win_demo = nil, -- { action, side, round, stage } DEM_WIN* first seen (round-win demo start)
    training = { active = false, segments = {}, current = nil, combos = 0 },
}
local favorites = { list = {}, scanned = false }
local batch, stop_batch, batch_tick, favorite_done
-- Manual checkbox (cfg.enabled) is user setting only; batch capture is
-- independent and must not flip/persist it.
local function replay_capture_enabled()
    return cfg.enabled or (batch and batch.active)
end
local read_replay_info -- forward (scope bug in reference)
local end_session, start_session, scan_favorites

local function timestamp() return os.date("%Y%m%d_%H%M%S") end
local function basename(p) return tostring(p):match("([^\\/]+)$") or tostring(p) end
local function safe(fn, ...) local ok, v = pcall(fn, ...); if ok then return v end end
local function norm_dir(d, default)
    if type(d) ~= "string" or d == "" then d = default end
    if not d:match("[/\\]$") then d = d .. "/" end
    return d
end
local function replay_dir() return norm_dir(cfg.replay_dir, DEFAULT_REPLAY_DIR) end
local function combo_dir() return norm_dir(cfg.combo_dir, DEFAULT_COMBO_DIR) end
local function is_absolute(d)
    return type(d) == "string" and (d:match("^%a:[/\\]") ~= nil or d:match("^\\\\") ~= nil)
end
local function ensure_dir(dir) -- create each parent level (nested custom folders)
    if not (fs and fs.create_dir) then return end
    local acc = ""
    for part in tostring(dir):gmatch("[^/\\]+") do
        if acc == "" and part:match("^%a:$") then acc = part -- drive root, do not create
        else
            acc = acc == "" and part or (acc .. "/" .. part)
            if not acc:match("^%a:$") then pcall(fs.create_dir, acc) end
        end
    end
end
-- Resolved folder for display/copy (os.execute/open-folder unavailable in
-- REFramework). Relative paths live under reframework/data.
local function resolved_folder(dir, default)
    dir = norm_dir(dir, default)
    local win = dir:gsub("/", "\\")
    if is_absolute(dir) then return win end
    return "Street Fighter 6\\reframework\\data\\" .. win
end
-- Inverse of resolved_folder for the single editable path field: the field
-- shows the resolved path, but config keeps storing the relative form.
-- Accepts the resolved form, an absolute path (any drive/UNC, kept as-is),
-- or a plain relative path (under reframework/data). Empty -> default.
local function parse_folder_input(text, default)
    text = tostring(text or ""):match("^%s*(.-)%s*$")
    if text == "" then return default end
    local lower = text:lower():gsub("/", "\\")
    for _, prefix in ipairs({ "street fighter 6\\reframework\\data\\", "reframework\\data\\" }) do
        if lower:sub(1, #prefix) == prefix then
            local rest = text:sub(#prefix + 1)
            return rest == "" and default or rest
        end
    end
    return text
end
local captured_cache = nil -- replay_id -> path
local captured_cache_dir = nil -- folder the cache belongs to
local mark_captured
local function push_file(name)
    for i=#state.files,1,-1 do if state.files[i]==name then table.remove(state.files,i) end end
    table.insert(state.files, 1, name)
    while #state.files > 8 do table.remove(state.files) end
end
local function save_json(name, tbl)
    local dir = name:match("^replay_") and replay_dir()
        or name:match("^combos_") and combo_dir() or BASE_DIR
    ensure_dir(dir)
    local path = dir .. name
    local ok, res = pcall(json.dump_file, path, tbl)
    if (not ok or res == false) and dir ~= "" and not is_absolute(dir) then
        path = name; ok, res = pcall(json.dump_file, path, tbl)
    elseif not ok or res == false then
        state.error = "write failed (absolute path may be blocked by REFramework fs): " .. path
    end
    if ok and res ~= false then
        push_file(path)
        local id = name:match("^replay_([%w]+)%.json$")
        if id then mark_captured(id, path) end
    end
    return ok and res ~= false, path
end
-- Captured-file cache: ONE fs.glob per scan/save/folder-change, never in draw
-- (per-row glob in the panel was the REFramework-window slowdown).
local function refresh_captured_cache()
    -- Merge, don't replace, when the folder is unchanged: fs.glob can come
    -- back empty/short (relative vs absolute path, fallback bare-filename
    -- saves), and replacing wiped the checkmark on returning to Favorites
    -- even though the capture file exists (in-game report). Folder change
    -- (cache nil'd in the panel, or a different dir here) starts fresh.
    if not captured_cache or captured_cache_dir ~= replay_dir() then
        captured_cache = {}
        captured_cache_dir = replay_dir()
    end
    -- fs.glob takes a REGEX, not a shell glob (reference Lua:
    -- fs.glob([[offline_replay_vault\\replay_.*\\.json]])). The old
    -- "replay_*.json" pattern never matched replay_<ID>.json, so after a
    -- game restart / script reset the cache came back empty and captured
    -- checkmarks were lost even though the files exist (in-game report).
    local dir = replay_dir()
    local esc = dir:gsub("([%.%+%-%(%)%[%]%^%$])", "\\%1")
    local patterns = {
        (esc:gsub("/", "\\\\")) .. [[replay_.*\.json]], -- backslash form (reference)
        esc .. [[replay_.*\.json]],                        -- forward-slash form
        [[replay_.*\.json]],                               -- bare-filename fallback saves
    }
    for _, pat in ipairs(patterns) do
        local found = safe(function() return fs.glob(pat) end)
        for _, path in ipairs(found or {}) do
            local id = tostring(path):match("replay_([%w]+)%.json$")
            if id and not captured_cache[id] then captured_cache[id] = path end
        end
    end
    return captured_cache
end
local function captured_path(replay_id)
    if not replay_id then return nil end
    if not captured_cache then refresh_captured_cache() end
    return captured_cache[tostring(replay_id):gsub("[^%w]", "")]
end
function mark_captured(replay_id, path)
    if replay_id and path then
        if not captured_cache then captured_cache = {} end
        captured_cache[tostring(replay_id):gsub("[^%w]", "")] = path
        for _, f in ipairs(favorites.list) do
            if tostring(f.replay_id):gsub("[^%w]", "") == tostring(replay_id):gsub("[^%w]", "") then f.saved = path end
        end
    end
end
local function type_name(v)
    local td = safe(function() return v:get_type_definition() end)
    return td, td and safe(function() return td:get_full_name() end) or "?"
end

local function read_prim(v)
    if type(v) ~= "userdata" then return v end
    local x = safe(function() return v:get_field("mValue") end)
    if x ~= nil then return x end
    return safe(function() return v.mValue end)
end

local function all_fields(td)
    local out, cur, guard = {}, td, 0
    while cur and guard < 16 do
        local nm = safe(function() return cur:get_full_name() end)
        if nm == "System.Object" or nm == "System.ValueType" then break end
        for _, f in ipairs(safe(function() return cur:get_fields() end) or {}) do
            if not safe(function() return f:is_static() end) then
                table.insert(out, f)
            end
        end
        cur = safe(function() return cur:get_parent_type() end)
        guard = guard + 1
    end
    return out
end

-- Read a managed System.Byte[] as a 1-based Lua table of integers 0..255.
local function read_bytes(arr, lim)
    local n = safe(function() return arr:get_size() end) or 0
    if lim and lim < n then n = lim end
    local bytes = {}
    for i = 0, n - 1 do
        local b = read_prim(safe(function() return arr:get_element(i) end)) or 0
        bytes[i + 1] = b & 0xFF
    end
    return bytes
end

local function get_list_items(list)
    local items = safe(function() return list:get_field("_items") end)
    local size = safe(function() return list:get_field("_size") end) or 0
    local out = {}
    for k = 0, size - 1 do out[#out + 1] = safe(function() return items:get_element(k) end) end
    return out
end

local function field_prim(obj, name)
    return read_prim(safe(function() return obj:get_field(name) end))
end

local FIGHTER_NAMES = {
    [1] = "Ryu", [2] = "Luke", [3] = "Kimberly", [4] = "Chun-Li", [5] = "Manon",
    [6] = "Zangief", [7] = "JP", [8] = "Dhalsim", [9] = "Cammy", [10] = "Ken",
    [11] = "Dee Jay", [12] = "Lily", [13] = "A.K.I.", [14] = "Rashid", [15] = "Blanka",
    [16] = "Juri", [17] = "Marisa", [18] = "Guile", [19] = "Ed", [20] = "E. Honda",
    [21] = "Jamie", [22] = "Akuma", [25] = "Sagat", [26] = "M. Bison", [27] = "Terry",
    [28] = "Mai", [29] = "Elena", [30] = "C.Viper", [31] = "Alex", [32] = "Ingrid",
    [33] = "Yasmin", [34] = "Arjun",
}

-- Filename-safe text: lowercase, only [a-z0-9-] ("E. Honda" -> "e-honda")
local function pin(obj)
    if obj then
        if not pcall(function() obj:add_ref_permanent() end) then pcall(function() obj:add_ref() end) end
    end
    return obj
end


local function slug(s) return tostring(s):lower():gsub("%.", ""):gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "") end
local function fighter_slug(id)
    local name = FIGHTER_NAMES[math.tointeger(tonumber(id) or -1) or -1]
    return name and slug(name) or ("c" .. tostring(id or "x"))
end
local function fnv1a(bytes)
    local h = 0x811C9DC5
    for i = 1, #bytes do h = ((h ~ bytes[i]) * 0x01000193) & 0xFFFFFFFF end
    return string.format("%08x", h)
end
local function input_key_of(brd)
    local input = safe(function() return brd:get_field("InputData") end)
    if not input then return nil end
    local bytes = read_bytes(input)
    return #bytes > 0 and (#bytes .. ":" .. fnv1a(bytes)) or nil
end
local function queue_origin(brd)
    local a = safe(function() return brd:get_address() end)
    local m = a and state.replay_meta[a]
    if m then return m.origin, m.replay_id, m.meta end
    return "unknown", nil, nil
end
local gBattle
local function read_charge(i)
    return safe(function()
        local cd = gBattle:get_field("Command"):get_data(nil)
        local ci = cd.StorageData.UserEngines[i].m_charge_infos
        if ci == nil or ci:get_Count() <= 0 then return nil end
        local entries = ci:get_Values()._dictionary._entries
        local out = {}
        for j = 0, 1 do
            local e = entries[j]
            local v = e and e.value
            out[#out + 1] = v and { v.charge_frame or 0, v.keep_frame or 0 } or { 0, 0 }
        end
        return out
    end)
end

-- Hit data (HitDT) of the attack that last hit this player. Same fields as the "Latest Attack Info" block of
-- display_info.lua (which reads it from the opponent: cPlayer[opponent].pDmgHitDT = the hit that opponent received).
-- Array order = HIT_DT_FIELDS (also written to the frames file header).
local HIT_DT_FIELDS = { "dmg", "focus_own", "focus_tgt", "super_own", "super_tgt", "hitstop_own", "hitstop_tgt",
                        "stun", "down_time", "juggle_limit", "juggle_add", "juggle_start" }
local function read_hit_dt(p)
    return safe(function()
        local h = p.pDmgHitDT
        if h == nil then return nil end
        return { h.DmgValue, h.FocusOwn, h.FocusTgt, h.SuperOwn, h.SuperTgt, h.HitStopOwner,
                 h.HitStopTarget, h.HitStun, h.DownTime, h.JuggleLimit, h.JuggleAdd, h.Juggle1st }
    end)
end


-- Collision-box capture (always on, schema v3; no checkbox).
-- Per frame we store only a kind mask plus bounds as integer milliunits
-- relative to player/entity x/y. Relative values repeat across frames, so the
-- compact column encoder stores them in tens of KB instead of the ~1 MB
-- absolute-float columns (and ~18 MB pretty-printed raw samples) from v1.
-- Raw rectangles are debug-only (cfg.hitbox_raw_test).
-- Field path/classification facts follow the community box viewers:
--   player.mpActParam.Collision.Infos._items
--   HitPos = attack-side, Attr = push, HitNo = hurt-side.
-- Offset is treated as the rectangle centre and Size as half-size, in the
-- same stage units as player x/y. That convention is what the test verifies.
local HitboxTest = {
    fields = { "kind", "rel_ox", "rel_oy", "half_sx", "half_sy", "TypeFlag", "CondFlag",
               "PoseBit", "GuardBit", "Type", "Immune", "HitNo", "Attr" },
    kinds = { "hit", "throw", "hurt", "hurt_invuln", "throw_hurt", "push",
              "clash", "proximity", "other" },
}
do
    local FIX = 6553600.0
    local MISSING = -99999

    local function number_value(v)
        if type(v) == "number" then return v end
        if type(v) == "boolean" then return v and 1 or 0 end
        if v == nil then return nil end
        local n = read_prim(v)
        if type(n) == "number" then return n end
        if type(n) == "boolean" then return n and 1 or 0 end
        return tonumber(safe(function() return v:call("ToString") end))
    end

    HitboxTest.number_value = number_value

    local function flag(rect, name)
        return number_value(safe(function() return rect[name] end))
    end

    local function has_field(rect, name)
        return safe(function() return rect:get_field(name) end) ~= nil
    end

    local function kind_code(rect, type_flag, cond_flag, pose_bit, guard_bit, type_no)
        if has_field(rect, "HitPos") then
            if (type_flag or 0) > 0 then return 1 end -- hit
            if ((type_flag or 0) == 0 and (pose_bit or 0) > 0) or cond_flag == 0x2C0 then
                return 2 -- throw
            end
            if guard_bit == 0 then return 7 end -- clash
            return 8 -- proximity
        elseif has_field(rect, "Attr") then
            return 6 -- push
        elseif has_field(rect, "HitNo") then
            if (type_flag or 0) > 0 then
                if type_no == 1 or type_no == 2 then return 4 end -- hurt_invuln
                return 3 -- hurt
            end
            return 5 -- throw_hurt
        end
        return 9 -- other
    end

    local function expand(bounds, min_x, max_x, min_y, max_y)
        if bounds.min_x == nil or min_x < bounds.min_x then bounds.min_x = min_x end
        if bounds.max_x == nil or max_x > bounds.max_x then bounds.max_x = max_x end
        if bounds.min_y == nil or min_y < bounds.min_y then bounds.min_y = min_y end
        if bounds.max_y == nil or max_y > bounds.max_y then bounds.max_y = max_y end
    end

    local function milli(value, base)
        if value == nil or base == nil then return nil end
        return math.floor((value - base) * 1000.0 + 0.5)
    end

    function HitboxTest.read(player, px, py, with_raw)
        local items = safe(function() return player.mpActParam.Collision.Infos._items end)
        if items == nil then return nil, nil end

        local counts = { 0, 0, 0, 0, 0, 0, 0, 0, 0 }
        local invalid, errors = 0, 0
        local atk, thr, hurt, phurt, thurt, push = {}, {}, {}, {}, {}, {}
        local raw = with_raw and {} or nil

        for _, rect in pairs(items) do
            if rect ~= nil then
                local ok = pcall(function()
                    local ox = rect.OffsetX.v / FIX
                    local oy = rect.OffsetY.v / FIX
                    local sx = rect.SizeX.v / FIX
                    local sy = rect.SizeY.v / FIX
                    local type_flag = flag(rect, "TypeFlag")
                    local cond_flag = flag(rect, "CondFlag")
                    local pose_bit = flag(rect, "PoseBit")
                    local guard_bit = flag(rect, "GuardBit")
                    local type_no = flag(rect, "Type")
                    local kind = kind_code(rect, type_flag, cond_flag, pose_bit, guard_bit, type_no)

                    if raw then
                        raw[#raw + 1] = {
                            kind,
                            px ~= nil and (ox - px) or MISSING,
                            py ~= nil and (oy - py) or MISSING,
                            sx, sy,
                            type_flag or MISSING, cond_flag or MISSING, pose_bit or MISSING,
                            guard_bit or MISSING, type_no or MISSING,
                            flag(rect, "Immune") or MISSING, flag(rect, "HitNo") or MISSING,
                            flag(rect, "Attr") or MISSING,
                        }
                    end

                    if sx <= 0 or sy <= 0 then
                        invalid = invalid + 1
                        return
                    end
                    counts[kind] = counts[kind] + 1

                    local min_x, max_x = ox - sx, ox + sx
                    local min_y, max_y = oy - sy, oy + sy
                    if kind == 1 then
                        expand(atk, min_x, max_x, min_y, max_y)
                    elseif kind == 2 then
                        expand(thr, min_x, max_x, min_y, max_y)
                    elseif kind == 3 then
                        -- TypeFlag bit 1 = strike-vulnerable, bit 2 =
                        -- projectile-vulnerable. Keep both bound sets: most
                        -- hurtboxes are TypeFlag 3, but single-bit frames exist.
                        if math.floor((type_flag or 0) / 1) % 2 == 1 then
                            expand(hurt, min_x, max_x, min_y, max_y)
                        end
                        if math.floor((type_flag or 0) / 2) % 2 == 1 then
                            expand(phurt, min_x, max_x, min_y, max_y)
                        end
                    elseif kind == 5 then
                        expand(thurt, min_x, max_x, min_y, max_y)
                    elseif kind == 6 then
                        expand(push, min_x, max_x, min_y, max_y)
                    end
                end)
                if not ok then errors = errors + 1 end
            end
        end

        -- Integer bits, not 2^(kind-1): Lua ^ returns a float, and the compact
        -- encoder then falls back to one JSON entry per frame for box_mask.
        local mask = 0
        for kind = 1, 9 do
            if counts[kind] > 0 then mask = mask + (1 << (kind - 1)) end
        end
        local summary = {
            box_mask = mask, box_errors = errors,
            box_atk_min_x_rel = milli(atk.min_x, px), box_atk_max_x_rel = milli(atk.max_x, px),
            box_atk_min_y_rel = milli(atk.min_y, py), box_atk_max_y_rel = milli(atk.max_y, py),
            box_thr_min_x_rel = milli(thr.min_x, px), box_thr_max_x_rel = milli(thr.max_x, px),
            box_thr_min_y_rel = milli(thr.min_y, py), box_thr_max_y_rel = milli(thr.max_y, py),
            box_hurt_min_x_rel = milli(hurt.min_x, px), box_hurt_max_x_rel = milli(hurt.max_x, px),
            box_hurt_min_y_rel = milli(hurt.min_y, py), box_hurt_max_y_rel = milli(hurt.max_y, py),
            box_phurt_min_x_rel = milli(phurt.min_x, px), box_phurt_max_x_rel = milli(phurt.max_x, px),
            box_phurt_min_y_rel = milli(phurt.min_y, py), box_phurt_max_y_rel = milli(phurt.max_y, py),
            box_thurt_min_x_rel = milli(thurt.min_x, px), box_thurt_max_x_rel = milli(thurt.max_x, px),
            box_thurt_min_y_rel = milli(thurt.min_y, py), box_thurt_max_y_rel = milli(thurt.max_y, py),
            box_push_min_x_rel = milli(push.min_x, px), box_push_max_x_rel = milli(push.max_x, px),
            box_push_min_y_rel = milli(push.min_y, py), box_push_max_y_rel = milli(push.max_y, py),
        }
        return summary, raw
    end

    -- via.sfix is 16.16 fixed point. Prefer the raw .v field; ToString is
    -- only a fallback because it is comparatively expensive every frame.
    function HitboxTest.sfix_floor(value)
        if value == nil then return nil end
        local raw = safe(function() return value.v end)
        if type(raw) == "number" then return math.floor(raw / 65536.0) end
        local n = tonumber(safe(function() return value:call("ToString") end))
        return n and math.floor(n) or nil
    end
end

local function read_player(cPlayer, cTeam, engines, i, with_boxes, with_raw)
    local p = cPlayer[i]
    local r = {}
    r.dir_raw   = safe(function() return p.pl_input_new end)  -- SCREEN direction + buttons: 1=up 2=down 4=left 8=right
    r.btn_raw   = safe(function() return p.pl_sw_new end)     -- SIDE-relative direction (4=forward 8=back) + buttons: 16 LP,32 MP,64 HP,128 LK,256 MK,512 HK
    r.facing_right = safe(function() return p.rl_dir end)
    r.hp        = safe(function() return p.vital_new end)
    r.hp_red    = safe(function() return p.vital_old end)
    r.drive     = safe(function() return p.focus_new end)
    r.super     = safe(function() return cTeam[i].mSuperGauge end)
    r.act_st    = safe(function() return p.act_st end)
    r.pose_st   = safe(function() return p.pose_st end)
    r.hitstop   = safe(function() return p.hit_stop end)
    r.hitstun   = safe(function() return p.damage_time end)
    r.blockstun = safe(function() return p.guard_time end)
    r.combo_cnt = safe(function() return p.combo_cnt end)
    -- Perfect Parry, trade, invincibility, and counter-hit research fields.
    -- Names from SF6_Tools / rkaganda; exact meaning still partly inferred.
    r.damage_type  = safe(function() return p.damage_type end)
    r.trade_dm     = safe(function() return p.trade_dm_flag end)
    r.muteki       = safe(function() return p.muteki_time end)
    r.catch_muteki = safe(function() return p.catch_muteki end)
    -- Extra fields. Names from SheldonsBoxes.lua and sf6_replays_data/replay_capture.lua;
    -- NOT verified here. heal_new vs vital_max meaning is unconfirmed (SheldonsBoxes uses heal_new
    -- as "max health" for its bars but vital_max for its ruler) - both are recorded raw on purpose.
    r.vital_max   = safe(function() return p.vital_max end)
    r.heal_new    = safe(function() return p.heal_new end)
    r.juggle      = safe(function() return p.combo_dm_air end)
    r.drive_wait  = safe(function() return p.focus_wait end)
    r.hp_wait     = safe(function() return p.healing_wait end)
    r.style_timer = safe(function() return p.style_timer end)
    r.spd_x       = safe(function() return p.speed.x.v / 6553600.0 end)
    r.spd_y       = safe(function() return p.speed.y.v / 6553600.0 end)
    r.acl_x       = safe(function() return p.alpha.x.v / 6553600.0 end)
    r.acl_y       = safe(function() return p.alpha.y.v / 6553600.0 end)
    r.pushback    = safe(function() return p.vector_zuri.speed.v / 6553600.0 end)
    r.charge      = read_charge(i)
    r.hit_dt      = read_hit_dt(p)
    -- counter state of the player being hit (found with the hit probe; inferred: dm = counter, fw = punish counter)
    r.counter_dm  = safe(function() return p.counter_dm_flag end)
    r.counter_fw  = safe(function() return p.counter_fw_flag end)
    -- special states (names from display_info.lua / the hit probe): buff mode + duration, poison duration, armor, SA buff
    r.style_no     = safe(function() return p.mStyleNo end)
    r.poison_timer = safe(function() return p.damage_cond.timer end)
    r.sp_armor     = safe(function() return p.sp_armor end)
    r.sa_buff      = safe(function() return p.mSABuff end)
    r.x         = safe(function() return p.pos.x.v / 6553600.0 end)
    r.y         = safe(function() return p.pos.y.v / 6553600.0 end)
    local engine = engines and safe(function() return engines[i]._Parent._Engine end)
    r.action_id = engine and safe(function() return engine:get_ActionID() end)
    r.action_frame = engine and safe(function()
        return HitboxTest.sfix_floor(engine:get_ActionFrame())
    end)
    r.action_end = engine and safe(function()
        return HitboxTest.sfix_floor(engine:get_ActionFrameNum())
    end)
    r.action_margin = engine and safe(function()
        return HitboxTest.sfix_floor(engine:get_MarginFrame())
    end)
    r.char_id   = safe(function()
        return gBattle:get_field("Player"):get_data(nil).mPlayerType[i].mValue
    end)
    if with_boxes then
        local bit_value = HitboxTest.number_value(safe(function() return p.BitValue end))
        if type(bit_value) == "number" then
            r.facing_bit = math.floor(bit_value / 128) % 2 == 1 and 1 or -1
        end
        local summary, raw = HitboxTest.read(p, r.x, r.y, with_raw)
        if summary then
            for k, v in pairs(summary) do r[k] = v end
            -- Temporary only: on_frame moves one deduped copy into session
            -- metadata and removes this field before the frame is stored.
            r._boxes_raw = raw
        end
    end
    return r
end

local function replay_fighters(brd)
    local out = {}
    local info = safe(function() return brd:get_field("ReplayInfo") end)
    local fa = info and safe(function() return info:get_field("Fighters") end)
    for k = 0, (fa and safe(function() return fa:get_size() end) or 0) - 1 do
        local f = safe(function() return fa:get_element(k) end)
        local id = f and field_prim(f, "FighterID")
        local n = tonumber(id)
        out[#out + 1] = { fighter_id = id, command_type = f and field_prim(f, "CommandType"),
            name = n and FIGHTER_NAMES[math.tointeger(n) or -1] or nil }
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Action names (action_id -> name) for both characters, from the game's own table.
-- Same path as rkaganda/sf6_replays_data (export_actions.lua) and MMDK:
--   gBattle.Resource.Data[i].FAB.StyleDict[*].ActionList[*] -> ActionID, MotionType, MotionID
--   nBattle.ACT_ID enum name (common moves) and animation name via
--   PBManager.Players[i].mpMot:getMotionInfo(MotionType, MotionID, MotionInfo) (without "esf###_")
-- Read-only: the only created object is a reused MotionInfo that the game
-- fills with the name. Included in each capture file.
-- ---------------------------------------------------------------------------
local function fld(o, name)
    if o == nil then return nil end
    local v = safe(function() return o:get_field(name) end)
    if v == nil then v = safe(function() return o[name] end) end
    return v
end

local function elem(arr, k)
    if arr == nil then return nil end
    local v = safe(function() return arr:get_element(k) end)
    if v == nil then v = safe(function() return arr[k] end) end
    return v
end

-- Values of a System.Collections.Generic.Dictionary (via internal _entries array)
local function dict_values(dict)
    local out = {}
    local entries = fld(dict, "_entries")
    local n = entries and safe(function() return entries:get_size() end) or 0
    for k = 0, n - 1 do
        local v = fld(elem(entries, k), "value")
        if v ~= nil then out[#out + 1] = v end
    end
    return out
end

local act_id_enum_cache = nil
local function act_id_enum()
    if act_id_enum_cache then return act_id_enum_cache end
    act_id_enum_cache = {}
    local td = safe(function() return sdk.find_type_definition("nBattle.ACT_ID") end)
    for _, f in ipairs(td and safe(function() return td:get_fields() end) or {}) do
        if safe(function() return f:is_static() end) then
            local v = math.tointeger(tonumber(read_prim(safe(function() return f:get_data(nil) end))) or -1)
            local name = safe(function() return f:get_name() end)
            if v and v >= 0 and name then act_id_enum_cache[v] = name end
        end
    end
    return act_id_enum_cache
end

local mot_info = nil
-- Animation-name lookup diagnostics (stored in capture): the first in-game
-- capture on 2026-10-14 had 0 animation names with no indication of the failing step.
local motion_diag = nil
local function diag_note(key, value)
    if motion_diag and motion_diag[key] == nil then motion_diag[key] = value end
end

local function motion_name(motion, mtype, mid)
    if motion == nil then diag_note("no_motion", true) return nil end
    if mtype == nil or mid == nil then diag_note("no_motion_id", true) return nil end
    -- The engine fills this object: it must stay alive.
    if not mot_info then
        local ok, obj = pcall(function() return sdk.create_instance("via.motion.MotionInfo") end)
        if not ok or not obj then diag_note("create_instance", tostring(obj)) return nil end
        mot_info = pin(obj)
        diag_note("mot_info_type", select(2, type_name(mot_info)))
    end
    local ok, err = pcall(function()
        motion:call("getMotionInfo(System.UInt32, System.UInt32, via.motion.MotionInfo)", mtype, mid, mot_info)
    end)
    if not ok then diag_note("getMotionInfo", tostring(err)) return nil end
    -- Two ways to read the name (rkaganda uses the second).
    local n = safe(function() return mot_info:call("get_MotionName") end)
    if n == nil then n = safe(function() return mot_info:get_MotionName() end) end
    if n == nil then n = safe(function() return mot_info:get_field("MotionName") end) end
    if n == nil then diag_note("get_MotionName", "nil") return nil end
    n = tostring(n):gsub("^esf%d%d%d_", "")
    if n == "" then diag_note("empty_name", true) end
    return n ~= "" and n or nil
end

-- Read a number from a game object: field, property (get_X), or enum/boxed value.
-- The second in-game test (2026-10-14) showed MotionType/MotionID nil via the simple path.
local function as_number(v)
    if type(v) == "number" then return v end
    if v == nil then return nil end
    local n = read_prim(v)
    if type(n) == "number" then return n end
    for _, f in ipairs({ "value__", "mValue", "Value" }) do
        n = safe(function() return v:get_field(f) end)
        if type(n) == "number" then return n end
    end
    return tonumber(safe(function() return v:call("ToString") end))
end

local function num_member(o, name)
    local n = as_number(fld(o, name))
    if n == nil then n = as_number(safe(function() return o:call("get_" .. name) end)) end
    return n
end

-- Field names of an object (diagnostics).
local function field_names(o, limit)
    local td = safe(function() return o:get_type_definition() end)
    local out = {}
    for _, f in ipairs(td and all_fields(td) or {}) do
        out[#out + 1] = safe(function() return f:get_name() end)
        if #out >= (limit or 40) then break end
    end
    return out
end

-- Elements of an array or List`1 (via _items/_size).
local function items_of(x)
    local out = {}
    if x == nil then return out end
    local n = safe(function() return x:get_size() end)
    local src = x
    if n == nil then
        src = fld(x, "_items")
        n = tonumber(read_prim(fld(x, "_size"))) or 0
    end
    for k = 0, (n or 0) - 1 do
        local v = elem(src, k)
        if v ~= nil then out[#out + 1] = v end
    end
    return out
end

-- Action MotionType/MotionID. In the current game version FAB.ACTION lacks these fields
-- (third test, 2026-10-14: ActionID, Frame, Projectile, Inherit, State, ActionFrame, Combo,
-- Category, Keys): the animation lives in a "MotionKey" inside Keys (key lists by type).
local function action_motion(act)
    local mt, mid = num_member(act, "MotionType"), num_member(act, "MotionID")
    if mt ~= nil and mid ~= nil then return mt, mid end
    local kinds = {}
    for _, list in ipairs(items_of(fld(act, "Keys"))) do
        local first = items_of(list)[1]
        local tn = first and select(2, type_name(first)) or "?"
        kinds[#kinds + 1] = tn
        -- MotionKey (not ExtMotionKey or FacialKey): the move's main animation.
        if tn:match("%.MotionKey$") or tn == "MotionKey" then
            mt, mid = num_member(first, "MotionType"), num_member(first, "MotionID")
            if mt ~= nil and mid ~= nil then return mt, mid end
        end
    end
    diag_note("key_types", table.concat(kinds, ","))
    return nil, nil
end

local action_names_cache = {}   -- fighter_id -> table (once per character per game session)

-- { fighter_id, count, names = { ["<action_id>"] = { enum = "...", motion = "..." } } }
local function action_names(i)
    local bt = gBattle or sdk.find_type_definition("gBattle")
    if not bt then return nil end
    local fid = safe(function() return bt:get_field("Player"):get_data(nil).mPlayerType[i].mValue end)
    if fid ~= nil and action_names_cache[fid] then return action_names_cache[fid] end
    local res = safe(function() return bt:get_field("Resource"):get_data(nil) end)
    local person = elem(fld(res, "Data"), i)
    local styles = dict_values(fld(fld(person, "FAB"), "StyleDict"))
    local pb = safe(function() return bt:get_field("PBManager"):get_data(nil) end)
    local players = fld(pb, "Players")
    local pbp = elem(players, i) or elem(fld(players, "_items"), i)   -- array or List
    local motion = fld(pbp, "mpMot")
    motion_diag = {
        pbmanager = pb ~= nil, players = players ~= nil and select(2, type_name(players)) or false,
        player = pbp ~= nil, motion = motion ~= nil and select(2, type_name(motion)) or false,
    }
    local enum = act_id_enum()
    local names, count = {}, 0
    for _, style in ipairs(styles) do
        for _, act in ipairs(dict_values(fld(style, "ActionList"))) do
            local id = math.tointeger(tonumber(read_prim(fld(act, "ActionID"))) or -1)
            if id and id >= 0 and not names[tostring(id)] then
                if count == 0 then
                    -- First-action diagnostics: type, fields, and MotionType/MotionID shape.
                    diag_note("action_type", select(2, type_name(act)))
                    diag_note("action_fields", table.concat(field_names(act, 40), ","))
                    local raw = fld(act, "MotionType")
                    diag_note("motion_type_raw", raw == nil and "nil" or (type(raw) .. ":" .. tostring(select(2, type_name(raw)))))
                    diag_note("motion_type_read", tostring(num_member(act, "MotionType")))
                    diag_note("motion_id_read", tostring(num_member(act, "MotionID")))
                end
                names[tostring(id)] = {
                    enum = enum[id],
                    motion = motion_name(motion, action_motion(act)),
                }
                count = count + 1
            end
        end
    end
    local out = { fighter_id = fid, count = count, names = names, motion_diag = motion_diag }
    if fid ~= nil and count > 0 then action_names_cache[fid] = out end
    return out
end

-- Playing replay: key (input_key), online ID, origin, and characters.

local function playing_replay_info()
    local mgr = sdk.get_managed_singleton("app.BattleReplayDataManager")
    local brd
    for _, it in ipairs(get_list_items(mgr and safe(function() return mgr:get_field("_ReplayList") end))) do
        brd = safe(function() return it:get_field("ReplayData") end); break
    end
    if not brd then return nil end
    local info = { input_key = input_key_of(brd), fighters = replay_fighters(brd) }
    info.origin, info.replay_id, info.meta = queue_origin(brd)
    return info
end
-- ---------------------------------------------------------------------------
-- Compact frames file (format v2): lossless. Every value of every frame is kept; only the layout changes.
-- json.dump_file pretty-prints every array element and key on its own line, which is most of the size of a
-- frames_*.json. A JSON *string* is never re-formatted, so the bulk data is stored as compact text columns.
--
--   frames = { n = <frame count>, scale = 6553600, cols = { [path] = "<t>:<tokens>", ... },
--              shapes = { [path] = {len, ...} }, json = { [path] = { i = "<frame idx list>", v = { "<json>", ... } } } }
--
--   path     "round" | "fight_st" | "stage_timer" | "play_timer" | "p1.<field>" | "p2.<field>" | "proj"
--            array fields are flattened to one column per element: "p1.hit_dt.1" ... "p1.charge.2.1"
--            (shapes[path] gives the array dimensions, used to rebuild them)
--   column   "<t>:<tokens>"  tokens are separated by ","; "v*k" repeats v k times; "n" = nil (field absent)
--            t = i  integer              token = decimal
--               x  fixed-point float     token = decimal raw integer, value = raw / scale (exact: the game stores
--                                        positions as raw / 6553600 and the encoder verifies it per column)
--               g  any other float       token = shortest text that parses back to the same double
--               b  boolean               token = 1 / 0
--   json     fields that are not scalar or fixed-shape arrays (probe dumps, the projectile list): only the frames
--            that have a value, i = 0-based frame indexes ("a,b,c" with the same "v*k" runs), v = compact JSON text
--   frame index in cols / json = position in the original frames array, 0-based
-- Decoding: split on ",", expand "v*k", parse by t; the original row of frame f has key K only when the token is not n.
-- ---------------------------------------------------------------------------
local encode_frames_compact, verify_frames_compact, compact_json_text
do   -- helpers live in this block so the main chunk stays under Lua's 200-locals limit
local COMPACT_SCALE = 6553600

local function fmt_float(v)
    for _, p in ipairs({ 15, 16, 17 }) do
        local s = string.format("%." .. p .. "g", v)
        if tonumber(s) == v then return s end
    end
    return string.format("%.17g", v)
end

local function json_str(s)
    return '"' .. s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
        return string.format("\\u%04x", c:byte())
    end) .. '"'
end

local json_compact
json_compact = function(v)
    local t = type(v)
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if math.type(v) == "integer" then return string.format("%d", v) end
        local f = fmt_float(v)
        if f:match("^-?%d+$") then f = f .. ".0" end   -- keep it a float when parsed back (0.0 must not become 0)
        return f
    elseif t == "boolean" then
        return v and "true" or "false"
    elseif t == "string" then
        return json_str(v)
    elseif t == "table" then
        local n, cnt = #v, 0
        for _ in pairs(v) do cnt = cnt + 1 end
        local out = {}
        if cnt == 0 then return "[]" end
        if n == cnt then
            for i = 1, n do out[i] = json_compact(v[i]) end
            return "[" .. table.concat(out, ",") .. "]"
        end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = tostring(k) end
        table.sort(keys)
        local byname = {}
        for k, val in pairs(v) do byname[tostring(k)] = val end
        for i, k in ipairs(keys) do out[i] = json_str(k) .. ":" .. json_compact(byname[k]) end
        return "{" .. table.concat(out, ",") .. "}"
    end
    return "null"
end

-- tokens -> "tok,tok*k,..." (runs of 3+ are collapsed)
local function rle(tokens, n)
    local out, i = {}, 1
    while i <= n do
        local tok, j = tokens[i], i
        while j < n and tokens[j + 1] == tok do j = j + 1 end
        local run = j - i + 1
        out[#out + 1] = run >= 3 and (tok .. "*" .. run) or string.rep(tok .. ",", run - 1) .. tok
        i = j + 1
    end
    return table.concat(out, ",")
end

local function scalar_kind(v)
    local t = type(v)
    if t == "boolean" then return "bool" end
    if t == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return nil end
        return math.type(v) == "integer" and "int" or "float"
    end
    return nil
end

local function is_fixed(v)
    if v == 0 and 1 / v < 0 then return false end   -- keep the sign of -0.0
    local raw = math.floor(v * COMPACT_SCALE + 0.5)
    return raw / COMPACT_SCALE == v and math.abs(raw) < 2 ^ 52
end

-- fixed-shape array (all leaves scalar, no holes, same dimensions) -> dims table, or nil
local function array_shape(v)
    if type(v) ~= "table" then return nil end
    local n, cnt = #v, 0
    for _ in pairs(v) do cnt = cnt + 1 end
    if n == 0 or n ~= cnt then return nil end
    local first = v[1]
    if type(first) == "table" then
        local sub = array_shape(first)
        if not sub then return nil end
        for i = 2, n do
            local s2 = array_shape(v[i])
            if not s2 or #s2 ~= #sub then return nil end
            for d = 1, #sub do if s2[d] ~= sub[d] then return nil end end
        end
        local dims = { n }
        for d = 1, #sub do dims[#dims + 1] = sub[d] end
        return dims
    end
    for i = 1, n do if not scalar_kind(v[i]) then return nil end end
    return { n }
end

local function same_dims(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local function leaf_at(v, idx)   -- idx = list of 1-based indexes
    for _, i in ipairs(idx) do v = v[i] end
    return v
end

local function all_indexes(dims)  -- row-major list of index lists
    local out, cur = {}, {}
    local function rec(d)
        if d > #dims then
            local c = {}
            for i = 1, #cur do c[i] = cur[i] end
            out[#out + 1] = c
            return
        end
        for i = 1, dims[d] do cur[d] = i; rec(d + 1) end
        cur[d] = nil
    end
    rec(1)
    return out
end

-- vals[1..n] (false-able, so absence is marked with the NIL sentinel); returns column string or nil
local function encode_scalar_column(vals, n, NIL)
    local kind
    for i = 1, n do
        local v = vals[i]
        if v ~= NIL then
            local k = scalar_kind(v)
            if not k then return nil end
            if kind == nil then kind = k elseif kind ~= k then return nil end
        end
    end
    local t = "i"
    if kind == "bool" then t = "b"
    elseif kind == "float" then
        t = "x"
        for i = 1, n do
            local v = vals[i]
            if v ~= NIL and not is_fixed(v) then t = "g"; break end
        end
    elseif kind == nil then t = "i" end
    local tokens = {}
    for i = 1, n do
        local v = vals[i]
        if v == NIL then tokens[i] = "n"
        elseif t == "b" then tokens[i] = v and "1" or "0"
        elseif t == "i" then tokens[i] = string.format("%d", v)
        elseif t == "x" then tokens[i] = string.format("%d", math.floor(v * COMPACT_SCALE + 0.5))
        else tokens[i] = fmt_float(v) end
    end
    return t .. ":" .. rle(tokens, n)
end

function encode_frames_compact(frames)
    local n = #frames
    local NIL = {}
    local out = { n = n, scale = COMPACT_SCALE, cols = {}, shapes = {}, json = {} }

    local function add_path(path, getter)
        -- 1) collect values
        local vals, any, dims, shaped, ok_shape = {}, false, nil, false, true
        for i = 1, n do
            local v = getter(frames[i])
            if v == nil then vals[i] = NIL
            else
                vals[i] = v
                any = true
                if type(v) == "table" then
                    local d = array_shape(v)
                    if not d then ok_shape = false
                    elseif dims == nil then dims = d; shaped = true
                    elseif not same_dims(dims, d) then ok_shape = false end
                else
                    if shaped then ok_shape = false end
                    shaped = shaped
                end
            end
        end
        if not any then return end
        -- 2) fixed-shape arrays: one column per element
        if dims and ok_shape then
            local mixed = false
            for i = 1, n do if vals[i] ~= NIL and type(vals[i]) ~= "table" then mixed = true end end
            if not mixed then
                local cols = {}
                for _, idx in ipairs(all_indexes(dims)) do
                    local lv = {}
                    for i = 1, n do lv[i] = (vals[i] == NIL) and NIL or leaf_at(vals[i], idx) end
                    local c = encode_scalar_column(lv, n, NIL)
                    if not c then cols = nil; break end
                    cols[#cols + 1] = { name = path .. "." .. table.concat(idx, "."), col = c }
                end
                if cols then
                    for _, c in ipairs(cols) do out.cols[c.name] = c.col end
                    out.shapes[path] = dims
                    return
                end
            end
        elseif not dims then
            -- 3) plain scalar column
            local c = encode_scalar_column(vals, n, NIL)
            if c then out.cols[path] = c; return end
        end
        -- 4) fallback: compact JSON text for the frames that have a value
        local idx, js = {}, {}
        for i = 1, n do
            if vals[i] ~= NIL then
                idx[#idx + 1] = string.format("%d", i - 1)
                js[#js + 1] = json_compact(vals[i])
            end
        end
        out.json[path] = { i = rle(idx, #idx), v = js }
    end

    local function union_keys(getter_table)
        local seen, list = {}, {}
        for i = 1, n do
            local t = getter_table(frames[i])
            if t then
                for k in pairs(t) do
                    if not seen[k] then seen[k] = true; list[#list + 1] = k end
                end
            end
        end
        table.sort(list)
        return list
    end

    for _, k in ipairs(union_keys(function(f)
        local t = {}
        for key, v in pairs(f) do if key ~= "p1" and key ~= "p2" then t[key] = v end end
        return t
    end)) do
        add_path(k, function(f) return f[k] end)
    end
    for _, slot in ipairs({ "p1", "p2" }) do
        for _, k in ipairs(union_keys(function(f) return f[slot] end)) do
            add_path(slot .. "." .. k, function(f) return f[slot] and f[slot][k] end)
        end
    end
    return out
end

    -- ---- self-check: decode what was just encoded and compare it with the original frames ---------------------
    -- Returns true, or false + reason. Used at save time: the compact file is only written if this passes.
    local function json_safe(v, depth)
        local t = type(v)
        if t == "boolean" or t == "string" then return true end
        if t == "number" then return v == v and v ~= math.huge and v ~= -math.huge end
        if t ~= "table" or depth > 12 then return false end
        local n, cnt = #v, 0
        for _ in pairs(v) do cnt = cnt + 1 end
        if cnt == 0 then return true end
        if n == cnt then
            for i = 1, n do if not json_safe(v[i], depth + 1) then return false end end
            return true
        end
        for k, val in pairs(v) do   -- objects: string keys only, no array part mixed in
            if type(k) ~= "string" or not json_safe(val, depth + 1) then return false end
        end
        return true
    end

    local function same_scalar(a, b)
        if type(a) ~= type(b) then return false end
        if type(a) == "boolean" then return a == b end
        if type(a) ~= "number" then return false end
        if math.type(a) ~= math.type(b) or a ~= b then return false end
        return a ~= 0 or 1 / a == 1 / b   -- sign of zero
    end

    local function decode_col(col, NIL)
        local t, body = col:sub(1, 1), col:sub(3)
        local vals, k = {}, 0
        for tok in body:gmatch("[^,]+") do
            local v, run = tok, 1
            local star = tok:find("*", 1, true)
            if star then v = tok:sub(1, star - 1); run = tonumber(tok:sub(star + 1)) end
            local val
            if v == "n" then val = NIL
            elseif t == "i" then val = math.tointeger(tonumber(v))
            elseif t == "x" then val = math.tointeger(tonumber(v)) / COMPACT_SCALE
            elseif t == "g" then val = tonumber(v) + 0.0
            elseif t == "b" then val = (v == "1")
            else return nil end
            if val == nil then return nil end
            for _ = 1, run do k = k + 1; vals[k] = val end
        end
        return vals, k
    end

    local function split_path(path)
        local a, b = path:match("^([^.]+)%.(.+)$")
        return a, b
    end

    local function original_at(frame, path)
        local slot, key = split_path(path)
        if slot == "p1" or slot == "p2" then
            local p = frame[slot]
            if p == nil then return nil end
            return p[key]
        end
        return frame[path]
    end

    function verify_frames_compact(frames, enc)
        local n, NIL = #frames, {}
        if enc.n ~= n or enc.scale ~= COMPACT_SCALE then return false, "header mismatch" end
        local decoded, covered = {}, {}
        for path, col in pairs(enc.cols) do
            local vals, k = decode_col(col, NIL)
            if not vals or k ~= n then return false, "column " .. path .. " has " .. tostring(k) .. " values" end
            decoded[path] = vals
        end
        local function in_shape(path)
            for sp in pairs(enc.shapes) do
                if path:sub(1, #sp + 1) == sp .. "." then return sp end
            end
            return nil
        end
        for path, vals in pairs(decoded) do
            if not in_shape(path) then
                covered[path] = true
                for i = 1, n do
                    local a, b = original_at(frames[i], path), vals[i]
                    if b == NIL then
                        if a ~= nil then return false, path .. " frame " .. (i - 1) .. ": value lost" end
                    elseif a == nil or not same_scalar(a, b) then
                        return false, path .. " frame " .. (i - 1) .. ": value differs"
                    end
                end
            end
        end
        for sp, dims in pairs(enc.shapes) do
            covered[sp] = true
            local idxs = all_indexes(dims)
            local leaf = {}
            for li, idx in ipairs(idxs) do
                leaf[li] = decoded[sp .. "." .. table.concat(idx, ".")]
                if not leaf[li] then return false, "missing column for " .. sp end
            end
            for i = 1, n do
                local a = original_at(frames[i], sp)
                if leaf[1][i] == NIL then
                    if a ~= nil then return false, sp .. " frame " .. (i - 1) .. ": array lost" end
                else
                    local d = array_shape(a)
                    if not d or not same_dims(d, dims) then return false, sp .. " frame " .. (i - 1) .. ": shape differs" end
                    for li, idx in ipairs(idxs) do
                        if not same_scalar(leaf_at(a, idx), leaf[li][i]) then return false, sp .. " frame " .. (i - 1) .. ": element differs" end
                    end
                end
            end
        end
        for path, e in pairs(enc.json) do
            covered[path] = true
            local idx = {}
            for tok in e.i:gmatch("[^,]+") do
                local v, run = tok, 1
                local star = tok:find("*", 1, true)
                if star then v = tok:sub(1, star - 1); run = tonumber(tok:sub(star + 1)) end
                for _ = 1, run do idx[#idx + 1] = tonumber(v) end
            end
            if #idx ~= #e.v then return false, path .. ": index/value count differs" end
            local want = {}
            for j, fi in ipairs(idx) do want[fi + 1] = e.v[j] end
            for i = 1, n do
                local a = original_at(frames[i], path)
                if a == nil then
                    if want[i] ~= nil then return false, path .. " frame " .. (i - 1) .. ": phantom value" end
                else
                    if not json_safe(a, 0) then return false, path .. " frame " .. (i - 1) .. ": not representable as JSON" end
                    if want[i] ~= json_compact(a) then return false, path .. " frame " .. (i - 1) .. ": json differs" end
                end
            end
        end
        -- every path that has a value in some frame must be covered by a column, a shape or a json entry
        local function check_keys(slot)
            for i = 1, n do
                local t = slot and frames[i][slot] or frames[i]
                if t then
                    for k, v in pairs(t) do
                        if not (not slot and (k == "p1" or k == "p2")) then
                            local path = slot and (slot .. "." .. k) or k
                            if v ~= nil and not covered[path] then return false, "path " .. path .. " not stored" end
                        end
                    end
                end
            end
            return true
        end
        for _, slot in ipairs({ false, "p1", "p2" }) do
            local ok, why = check_keys(slot)
            if not ok then return false, why end
        end
        return true
    end
    compact_json_text = json_compact
end


local MIN_AUTO_FRAMES = 60
local PROJ_FIELDS = { "owner", "action_id", "x", "y", "spd_x", "spd_y", "slot" }
-- Schema v3 appends these (hitboxes always captured). Bounds are integer milliunits
-- relative to entity x/y. Trailing absent bound groups are omitted (row
-- lengths 10/14/18/22); a skipped group before a present one uses 999999.
-- facing_bit 0 means absent.
local PROJ_FIELDS_HITBOX = { "owner", "action_id", "x", "y", "spd_x", "spd_y", "slot",
    "box_mask", "box_errors", "facing_bit",
    "box_atk_min_x_rel", "box_atk_max_x_rel", "box_atk_min_y_rel", "box_atk_max_y_rel",
    "box_hurt_min_x_rel", "box_hurt_max_x_rel", "box_hurt_min_y_rel", "box_hurt_max_y_rel",
    "box_phurt_min_x_rel", "box_phurt_max_x_rel", "box_phurt_min_y_rel", "box_phurt_max_y_rel" }
local function get_flowmap_id()
    return safe(function()
        local bfm = sdk.get_managed_singleton("app.bFlowManager")
        local work = bfm and bfm:get_field("m_flow_work")
        return work and work._FlowMap and work._FlowMap._ID
    end)
end
local function read_projectiles(cPlayer, with_boxes)
    return safe(function()
        local work = gBattle:get_field("Work"):get_data(nil).Global_work
        local a0 = safe(function() return cPlayer[0]:get_address() end)
        local a1 = safe(function() return cPlayer[1]:get_address() end)
        local out = {}
        for i, obj in pairs(work) do
            if obj ~= nil and obj.owner_add ~= nil then
                local row = safe(function()
                    local addr = a0 and obj:get_address()
                    if addr ~= nil and (addr == a0 or addr == a1) then return nil end
                    local x, y = obj.pos.x.v / 6553600, obj.pos.y.v / 6553600
                    local out_row = { obj.pl_no, obj.mActionId, x, y,
                             obj.speed.x.v / 6553600, obj.speed.y.v / 6553600, i }
                    if with_boxes then
                        local summary = HitboxTest.read(obj, x, y, false)
                        local bit_value = HitboxTest.number_value(safe(function() return obj.BitValue end))
                        local facing = 0
                        if type(bit_value) == "number" then
                            facing = math.floor(bit_value / 128) % 2 == 1 and 1 or -1
                        end
                        out_row[#out_row + 1] = summary and summary.box_mask or 0
                        out_row[#out_row + 1] = summary and summary.box_errors or 0
                        out_row[#out_row + 1] = facing
                        local groups = {
                            { "box_atk_min_x_rel", "box_atk_max_x_rel", "box_atk_min_y_rel", "box_atk_max_y_rel" },
                            { "box_hurt_min_x_rel", "box_hurt_max_x_rel", "box_hurt_min_y_rel", "box_hurt_max_y_rel" },
                            { "box_phurt_min_x_rel", "box_phurt_max_x_rel", "box_phurt_min_y_rel", "box_phurt_max_y_rel" },
                        }
                        local last_group = 0
                        for gi, group in ipairs(groups) do
                            if summary and summary[group[1]] ~= nil then last_group = gi end
                        end
                        for gi = 1, last_group do
                            for _, name in ipairs(groups[gi]) do
                                local v = summary and summary[name]
                                out_row[#out_row + 1] = v == nil and 999999 or v
                            end
                        end
                    end
                    return out_row
                end)
                if row then out[#out + 1] = row end
            end
        end
        if #out == 0 then return nil end
        return out
    end)
end

function start_session(is_replay, force)
    local info = is_replay and playing_replay_info() or nil
    if info and info.replay_id and captured_path(info.replay_id) and not force then
        state.capture_skipped = true
        state.status = "already captured: replay_" .. info.replay_id .. ".json"
        return
    end
    state.session = {
        kind = is_replay and "replay" or "training",
        started_at = os.date("%Y-%m-%d %H:%M:%S"),
        input_key = info and info.input_key, replay_id = info and info.replay_id,
        origin = info and info.origin, fighters = info and info.fighters,
        meta = info and info.meta, hit_dt_fields = HIT_DT_FIELDS,
        actions = { safe(action_names, 0) or {}, safe(action_names, 1) or {} },
        hitbox_test = true, -- always captured (field name kept for schema compat)
        hitbox_raw_test = cfg.hitbox_raw_test == true,
        box_samples = {}, box_seen = {},
        frames = {},
    }
    state.last_key, state.capturing, state.user_control = nil, true, false
    state.status = "capturing..."
    if (state.last_fight_st or 0) == 0 then
        state.session.armed = true
        state.status = "capturing: armed, waiting for the fight..."
    end
end

local function encode_verified(frames)
    local okc, enc = pcall(encode_frames_compact, frames)
    if okc and type(enc) == "table" then
        local okv, verdict = pcall(verify_frames_compact, frames, enc)
        if okv and verdict == true then
            if enc.json == nil then enc.json = {} end
            if enc.shapes == nil then enc.shapes = {} end
            return enc
        end
    end
    return nil
end

function end_session(reason)
    local s = state.session
    state.capturing, state.session, state.capture_skipped = false, nil, true
    if not s or #s.frames == 0 then
        if s then state.status = "capture ended with 0 frames (" .. tostring(reason) .. ")" end
        return
    end
    if reason ~= "manual" and #s.frames < MIN_AUTO_FRAMES then return end
    local complete = reason == "match end"
    local hitbox_payload = s.hitbox_test and {
        version = 3,
        geometry = "offset centre, size half-size, stage units",
        bounds = "box_*_rel are integer milliunits relative to player/entity x/y; absolute = x/y + rel/1000; proj trailing absent bound groups omitted, skipped group bound 999999, facing_bit 0 absent",
        box_kinds = HitboxTest.kinds,
        box_fields = s.hitbox_raw_test and HitboxTest.fields or nil,
        samples = s.hitbox_raw_test and (s.box_samples or {}) or nil,
    } or nil
    local proj_fields = s.hitbox_test and PROJ_FIELDS_HITBOX or PROJ_FIELDS
    if s.kind == "training" then
        -- lightweight combo file: raw segments only, dashboard segments/values later
        local segs = {}
        for _, seg in ipairs(state.training.segments) do
            local rows = {}
            for i = seg.first, seg.last do rows[#rows + 1] = s.frames[i] end
            segs[#segs + 1] = { first_frame = seg.first - 1, last_frame = seg.last - 1,
                attacker = seg.attacker, frames = encode_verified(rows) or rows }
        end
        local c0 = s.frames[1].p1 and s.frames[1].p1.char_id
        local name = string.format("combos_%s_%s.json", fighter_slug(c0), timestamp())
        local ok, path = save_json(name, {
            version = 1, type = "training_combos", started_at = s.started_at,
            hit_dt_fields = HIT_DT_FIELDS, proj_fields = proj_fields,
            hitbox_test = hitbox_payload,
            actions = s.actions, segments = segs,
        })
        state.training.active, state.training.segments, state.training.current = false, {}, nil
        state.status = (ok and "combos saved: " or "failed to save combos: ") .. path
        return
    end
    local meta = s.meta or {}
    meta.fighters = s.fighters
    meta.origin = s.origin
    meta.input_key = s.input_key
    meta.captured_at = s.started_at
    meta.complete = complete
    local payload = {
        version = 1, replay_id = s.replay_id, meta = meta,
        encoding = "compact columns v2 (see frames.cols/shapes/json; dashboard decodes)",
        hit_dt_fields = HIT_DT_FIELDS, proj_fields = proj_fields,
        hitbox_test = hitbox_payload,
        frame_count = #s.frames, ended_reason = reason,
        frames = encode_verified(s.frames) or s.frames,
        actions = s.actions, annotations = {}, favorite = false,
        -- review = nil (absent in JSON)
    }
    local name = s.replay_id and ("replay_" .. tostring(s.replay_id):gsub("[^%w]", "") .. ".json")
        or string.format("replay_local_%s.json", timestamp())
    local ok, path = save_json(name, payload)
    state.status = (ok and "saved: " or "failed to save: ") .. path
    if ok and s.replay_id then
        for _, f in ipairs(favorites.list) do if f.replay_id == s.replay_id then f.saved = path end end
    end
end

-- training combo segmentation: segment opens on first HP drop, closes when combo ends
local function training_track(row, idx)
    if not state.training.active then return end
    local cur = state.training.current
    local prev = state.session.frames[idx - 1]
    if not cur and prev then
        for _, side in ipairs({ "p1", "p2" }) do
            local other = side == "p1" and "p2" or "p1"
            if prev[other].hp and row[other].hp and row[other].hp < prev[other].hp then
                state.training.current = { first = math.max(1, idx - 30), attacker = side, last_hit = idx }
                break
            end
        end
    elseif cur then
        local def = cur.attacker == "p1" and "p2" or "p1"
        if prev and prev[def].hp and row[def].hp and row[def].hp < prev[def].hp then cur.last_hit = idx end
        local combo = row[cur.attacker].combo_cnt or 0
        if idx - cur.last_hit > 90 and combo == 0 then
            cur.last = idx
            state.training.segments[#state.training.segments + 1] = cur
            state.training.combos = #state.training.segments
            state.training.current = nil
        end
    end
end

-- Rewind invalidation: manual Tab/W/pause/alt-tab help is allowed during
-- replay capture (batch and manual); the only fatal input is going
-- backward, which would duplicate/corrupt the frame sequence. Discard the
-- session unsaved and stop the batch; capture_skipped prevents an immediate
-- partial restart mid-replay (cleared when battle is left, fight_st 0).
local function discard_session_rewind(detail)
    local id = state.session and state.session.replay_id
    state.capturing, state.session, state.capture_skipped = false, nil, true
    state.post_match_skip = false
    local msg = "rewind detected (" .. detail .. "): capture discarded"
        .. (id and (" for replay " .. tostring(id)) or "")
    if batch and batch.active and stop_batch then
        stop_batch("stopped: " .. msg)
    end
    state.status = msg
end

-- Segment order within a round. stage_timer resets at segment transitions
-- (proof capture: fight 2->3 stage 265->0, round change 6->1 stage ->0,
-- 1->3 ->0), so max stage_timer is tracked per (round, segment) and reset
-- on forward transitions. Backward = round decreases, segment order
-- decreases within a round, or stage_timer drops >2f below the segment max
-- (pause freezes it, speed/skip jump forward, neither goes backward).
local function rw_segment(fight_st)
    if fight_st == 1 or fight_st == 2 then return 1 end -- demo
    if fight_st == 3 then return 2 end -- intro
    if fight_st == 4 then return 3 end -- fight
    if fight_st == 5 or fight_st == 6 then return 4 end -- round win/between
    if fight_st == 7 then return 5 end -- match end
    return nil
end
-- returns true if rewound (session discarded, caller must stop capturing)
local function rewind_check(round, fight_st, stage_timer)
    local sess = state.session
    if not sess or sess.kind ~= "replay" then return false end
    local seg = rw_segment(fight_st)
    if not seg then return false end
    if sess.rw_round == nil then
        sess.rw_round, sess.rw_seg, sess.rw_max = round, seg, stage_timer
        return false
    end
    if round < sess.rw_round then
        discard_session_rewind(string.format("round %d -> %d", sess.rw_round, round))
        return true
    end
    if round > sess.rw_round or seg > sess.rw_seg then
        sess.rw_round, sess.rw_seg, sess.rw_max = round, seg, stage_timer
        return false
    end
    if seg < sess.rw_seg then
        discard_session_rewind(string.format("round %d segment %d -> %d",
            round, sess.rw_seg, seg))
        return true
    end
    if stage_timer < sess.rw_max - 2 then
        discard_session_rewind(string.format("round %d stage_timer %d -> %d",
            round, sess.rw_max, stage_timer))
        return true
    end
    if stage_timer > sess.rw_max then sess.rw_max = stage_timer end
    return false
end

local function on_frame()
    gBattle = gBattle or sdk.find_type_definition("gBattle")
    if not gBattle then return end
    local sGame = safe(function() return gBattle:get_field("Game"):get_data(nil) end)
    if not sGame then return end
    local fight_st = sGame.fight_st or 0
    state.last_stage_timer = sGame.stage_timer
    local prev_st = state.last_fight_st
    state.last_fight_st = fight_st
    local is_replay = state.in_replay or get_flowmap_id() == 10
    if state.capturing and state.session and state.session.armed then
        if fight_st == 0 then return end
        state.session.armed = nil
    end
    if state.capturing and not state.training.active
        and (fight_st == 0 or (fight_st == 7 and prev_st ~= 7)) then
        -- match-win demo (fight_st 7) starts after capture ends; manual_tick
        -- still owes it one Tab press (see post_match_skip there)
        if fight_st == 7 and cfg.skip_end and is_replay and not state.user_control then
            state.post_match_skip = true
        end
        end_session(fight_st == 7 and "match end" or "left battle")
        return
    end
    if fight_st == 0 then state.capture_skipped = false; return end
    if not state.capturing then
        if not replay_capture_enabled() or state.capture_skipped or not is_replay or fight_st == 7 then return end
        start_session(true, cfg.overwrite or (batch and batch.active and batch.overwrite))
        if not state.capturing then return end
    end
    local sRound = safe(function() return gBattle:get_field("Round"):get_data(nil) end)
    local round = sRound and sRound.RoundNo or 0
    state.current_round = round -- 0-based; final-round check for win skip
    local stage_timer = sGame.stage_timer or 0
    -- before dedup: a rewind lands on already-seen (round, stage_timer) keys
    if is_replay and rewind_check(round, fight_st, stage_timer) then return end
    local key = round * 1000000 + stage_timer
    if key == state.last_key then return end
    state.last_key = key
    local sPlayer = safe(function() return gBattle:get_field("Player"):get_data(nil) end)
    local sTeam = safe(function() return gBattle:get_field("Team"):get_data(nil) end)
    if not sPlayer or not sTeam then return end
    local engines = safe(function()
        return gBattle:get_field("Rollback"):get_data():GetLatestEngine().ActEngines
    end)
    local sess = state.session
    local with_boxes = sess and sess.hitbox_test == true
    local with_raw = sess and sess.hitbox_raw_test == true
    local row = {
        round = round, stage_timer = stage_timer,
        play_timer = sRound and sRound.play_timer, fight_st = fight_st,
        p1 = read_player(sPlayer.mcPlayer, sTeam.mcTeam, engines, 0, with_boxes, with_raw),
        p2 = read_player(sPlayer.mcPlayer, sTeam.mcTeam, engines, 1, with_boxes, with_raw),
    }
    if with_raw then
        for side_index, side in ipairs({ "p1", "p2" }) do
            local player = row[side]
            local raw = player._boxes_raw
            player._boxes_raw = nil
            if raw and #raw > 0 and player.action_id ~= nil and player.action_frame ~= nil then
                local key = table.concat({
                    tostring(player.char_id), tostring(player.action_id),
                    tostring(player.action_frame), tostring(player.facing_bit),
                    tostring(player.style_no), tostring(player.pose_st),
                    tostring(player.act_st),
                    tostring(player.box_mask),
                }, ":")
                if not sess.box_seen[key] then
                    sess.box_seen[key] = true
                    sess.box_samples[#sess.box_samples + 1] = {
                        frame = #sess.frames, round = round, stage_timer = stage_timer,
                        side = side_index, char_id = player.char_id,
                        action_id = player.action_id, action_frame = player.action_frame,
                        action_end = player.action_end, facing_bit = player.facing_bit,
                        x = player.x, y = player.y, style_no = player.style_no,
                        pose_st = player.pose_st, act_st = player.act_st,
                        rects = raw,
                    }
                end
            end
        end
    end
    if fight_st == 5 and prev_st ~= 5 then state.demo_down, state.win_demo = false, nil end
    if fight_st == 4 and prev_st ~= 4 then state.win_demo = nil end
    if fight_st == 5 and (row.p1.act_st == 34 or row.p2.act_st == 34) then
        state.demo_down = true -- loser fully down: KO banner over, win demo established
    end
    -- Round-win demo start, state-based: winner enters a DEM_WIN* action
    -- (e.g. DEM_WIN_03_long; proof capture: DEM_WIN_04 at fight_st 6,
    -- 161f after fight_st 5 entry). Names come from the session action
    -- tables captured at start_session; unavailable (already-captured
    -- replay, no session) leaves win_demo nil and the frame-count
    -- fallback in win_skip_ready applies.
    if (fight_st == 5 or fight_st == 6) and not state.win_demo
        and state.session and state.session.actions then
        for i, side in ipairs({ "p1", "p2" }) do
            local aid = math.tointeger(tonumber(row[side].action_id) or -1)
            local tbl = state.session.actions[i]
            local entry = aid and tbl and tbl.names and tbl.names[tostring(aid)]
            local name = entry and (entry.motion or entry.enum)
            if name and name:match("^DEM_WIN") then
                state.win_demo = { action = name, side = side,
                    round = round, stage = stage_timer }
                break
            end
        end
    end
    local proj = read_projectiles(sPlayer.mcPlayer, with_boxes)
    if proj then row.proj = proj end
    sess.frames[#sess.frames + 1] = row
    training_track(row, #sess.frames)
end

-- CommonReplayInfo whitelist: display/analysis fields only.
-- Stripped: platform_online_id, rebe_subject (UUID), circle_id, leader, emblem.
-- short_id kept: public Buckler profile ID for player-name links.
local function prim_field(o, name) return read_prim(safe(function() return o:get_field(name) end)) end
local function str_field(o, name)
    local v = safe(function() return o:get_field(name) end)
    if type(v) == "string" then return v end
    return v and safe(function() return v:call("ToString") end) or nil
end
function read_replay_info(o)
    if not o then return nil, nil end
    local meta = {
        replay_id = str_field(o, "replay_id"),
        battle_version = prim_field(o, "battle_version"),
        replay_battle_type = prim_field(o, "replay_battle_type"),
        replay_battle_sub_type = prim_field(o, "replay_battle_sub_type"),
        uploaded_at = prim_field(o, "uploaded_at"), views = prim_field(o, "views"),
        players = {},
    }
    for n, fld in ipairs({ "player1_info", "player2_info" }) do
        local pi = safe(function() return o:get_field(fld) end)
        if pi then
            local player = safe(function() return pi:get_field("player") end)
            local circle = safe(function() return pi:get_field("main_circle") end)
            local results = {}
            for _, e in ipairs(get_list_items(safe(function() return pi:get_field("round_results") end))) do
                results[#results + 1] = read_prim(e)
            end
            meta.players[n] = {
                nick = player and str_field(player, "fighter_id"),
                short_id = player and prim_field(player, "short_id"),
                platform_id = player and prim_field(player, "platform_id"),
                clan = circle and str_field(circle, "circle_name"),
                character_id = prim_field(pi, "character_id"),
                playing_character_id = prim_field(pi, "playing_character_id"),
                battle_input_type = prim_field(pi, "battle_input_type"),
                home_id = prim_field(pi, "home_id"),
                league_point = prim_field(pi, "league_point"),
                league_rank = prim_field(pi, "league_rank"),
                master_league = prim_field(pi, "master_league"),
                master_rating = prim_field(pi, "master_rating"),
                master_rating_ranking = prim_field(pi, "master_rating_ranking"),
                title_plate = prim_field(pi, "title_plate"),
                round_results = results,
            }
        end
    end
    return meta, meta.replay_id
end

local FAV_MAX_DEPTH, FAV_MAX_NODES, FAV_MAX_ELEMS = 5, 1500, 300
function scan_favorites()
    local ufm = sdk.get_managed_singleton("app.UIFlowManager")
    if not ufm then error("app.UIFlowManager not found", 0) end
    local seen, nodes, queue, found = {}, 0, {}, {}
    local function visit(o, path, depth)
        if not o or nodes >= FAV_MAX_NODES then return end
        local a = safe(function() return o:get_address() end)
        if not a or seen[a] then return end
        seen[a] = true; nodes = nodes + 1
        queue[#queue + 1] = { o = o, path = path, depth = depth }
    end
    for _, h in ipairs(get_list_items(safe(function() return ufm:get_field("_Handles") end))) do
        local param = safe(function() return h:get_field("<Param>k__BackingField") end)
        local _, pname = type_name(param)
        if param and pname:find("Replay") then visit(param, pname, 0) end
    end
    local qi = 1
    while qi <= #queue do
        local n = queue[qi]; qi = qi + 1
        local td, tname = type_name(n.o)
        if tname:sub(-#"CommonReplayInfo") == "CommonReplayInfo" then
            local meta, id = read_replay_info(n.o)
            if id then found[#found + 1] = { path = n.path, replay_id = id, meta = meta } end
        elseif tname:find("^System%.Collections%.Generic%.List`1") then
            local items = get_list_items(n.o)
            for k = 1, math.min(#items, FAV_MAX_ELEMS) do
                visit(items[k], n.path .. "[" .. (k - 1) .. "]", n.depth + 1)
            end
        elseif tname:sub(-2) == "[]" then
            local size = safe(function() return n.o:get_size() end) or 0
            for k = 0, math.min(size, FAV_MAX_ELEMS) - 1 do
                local e = safe(function() return n.o:get_element(k) end)
                if type(e) == "userdata" then visit(e, n.path .. "[" .. k .. "]", n.depth + 1) end
            end
        elseif tname:find("^app%.") and n.depth < FAV_MAX_DEPTH then
            for _, f in ipairs(all_fields(td)) do
                local name = safe(function() return f:get_name() end)
                local v = name and safe(function() return n.o:get_field(name) end)
                if type(v) == "userdata" then visit(v, n.path .. "." .. name, n.depth + 1) end
            end
        end
    end
    local source = {}
    for _, e in ipairs(found) do
        if e.path:find("DisplayListData", 1, true) then source[#source + 1] = e end
    end
    if #source == 0 then source = found end
    refresh_captured_cache()
    -- Preserve checkmarks from the previous list: a rescan must never
    -- un-check a replay already captured this session.
    local prev_saved = {}
    for _, f in ipairs(favorites.list) do
        if f.saved then prev_saved[tostring(f.replay_id):gsub("[^%w]", "")] = f.saved end
    end
    local list, by_id = {}, {}
    for _, e in ipairs(source) do
        if not by_id[e.replay_id] then
            by_id[e.replay_id] = true
            list[#list + 1] = { replay_id = e.replay_id, meta = e.meta,
                saved = captured_path(e.replay_id)
                    or prev_saved[tostring(e.replay_id):gsub("[^%w]", "")] }
        end
    end
    favorites.list, favorites.scanned = list, true
    local missing = 0
    for _, f in ipairs(list) do if not f.saved then missing = missing + 1 end end
    return #list, missing
end
local VK_ESCAPE = 0x1B
local VK_NAMES = {
    [0x08] = "Backspace", [0x09] = "Tab", [0x0D] = "Enter", [0x13] = "Pause", [0x14] = "CapsLock",
    [0x20] = "Space", [0x21] = "PageUp", [0x22] = "PageDown", [0x23] = "End", [0x24] = "Home",
    [0x25] = "Left", [0x26] = "Up", [0x27] = "Right", [0x28] = "Down", [0x2D] = "Insert",
    [0x2E] = "Delete", [0x6A] = "Num*", [0x6B] = "Num+", [0x6D] = "Num-", [0x6E] = "Num.",
    [0x6F] = "Num/", [0x90] = "NumLock", [0x91] = "ScrollLock", [0xBA] = ";", [0xBB] = "=",
    [0xBC] = ",", [0xBD] = "-", [0xBE] = ".", [0xBF] = "/", [0xC0] = "`", [0xDB] = "[",
    [0xDC] = "Backslash", [0xDD] = "]", [0xDE] = "'",
}
for i = 0, 9 do VK_NAMES[0x30 + i] = tostring(i); VK_NAMES[0x60 + i] = "Num" .. i end
for i = 0, 25 do VK_NAMES[0x41 + i] = string.char(65 + i) end
for i = 1, 24 do VK_NAMES[0x6F + i] = "F" .. i end
-- Fixed order for rebind key capture (mouse, Esc, and modifiers excluded).
local BINDABLE_VKS = {}
for vk in pairs(VK_NAMES) do BINDABLE_VKS[#BINDABLE_VKS + 1] = vk end
table.sort(BINDABLE_VKS)

local function key_down(vk) return safe(function() return reframework:is_key_down(vk) end) == true end
local function notify(msg) state.status = msg end
local function in_battle() return state.in_replay or (state.last_fight_st or 0) ~= 0 end
do
local FLOW_INFO_ONLINE = "app.UICFNReplayInfoOnline.FlowParam"
local FLOW_ENJOY = "app.UIEnjoy.FlowParam"
local BATCH_IGNORED_VKS = { [0x2D] = true, [0x14] = true, [0x90] = true, [0x91] = true } -- Insert, lock keys
local KEY_FLAG_HOLD, KEY_FLAG_RELEASE = 1, 4 -- key held / released (keyboard_probe.json)
local FAV_HOLD_UPDATES = 3           -- Updates with key held (real key was 1 to 4)
local KEY_FLAG_TRIGGER = 11        -- Freshly pressed key flags (same value as rkaganda)
local FAV_SETTLE_FRAMES = 30         -- wait for screen to settle before pressing
local FAV_KEY_GAP = 20               -- frames between two keys
local FAV_LIST_SETTLE_SECONDS = 3    -- wait when returning from replay to list
local FAV_SPEED_TARGET = 8           -- target replay speed via W (fight frames per drawn frame)
local FAV_SPEED_WINDOW = 12          -- drawn frames per speed measurement between W presses.
                                     -- Was 60: one W = one speed step, so reaching max took
                                     -- ~8 presses x 60f = ~8s of slow ramp (user-tested:
                                     -- changing the round-start wait had no visible effect,
                                     -- the window was the delay). 12f still measures
                                     -- stage_timer/drawn-frame reliably and ramps in ~1-2s.
                                     -- Measurement (not blind press count) prevents
                                     -- overshooting past max speed.
local FAV_SPEED_MAX_PRESSES = 8      -- per replay
local FAV_TIMEOUT_SCREEN = 20        -- seconds for screen to change after keys
local FAV_RETRY_SECONDS = 3          -- repeat key if screen did not change in time
local FAV_MAX_RETRIES = 4
local FAV_TIMEOUT_DOWNLOAD = 60      -- seconds between confirm and replay start
local FAV_TIMEOUT_REPLAY = 20 * 60   -- seconds for replay to end

batch = { active = false, hooks = false, active_vk = nil, keys = {}, key_obj = {}, log = {}, updates = 0 }

-- Replay end screen. Favorites: UIEnjoy. Vault backup test (in game, 2026-10-30): the
-- Play Again / End Replay menu (app.esports.UIReplayResultMenu.Param), cursor on Play Again; S, F = End Replay.
local FLOW_RESULT = "app.esports.UIReplayResultMenu.Param"
function batch.end_screen(top)
    -- Screen TYPE only, NOT proof the match ended: UIEnjoy is also the
    -- replay HUD flow during playback (batch_log 2026-12-13 12:43:
    -- top=UIEnjoy at fight_st 3 right after intro skip, and through
    -- fight_st 4). Treating UIEnjoy alone as "finished" queued S,F
    -- during the fight, left the playing phase (no speed-up, no
    -- round-win skip) and stopped in to_list. Callers must combine
    -- this with batch.finished, which is set only on real match end
    -- (fight_st 7 observed, result menu, or replay flow ended after
    -- the fight was seen). FLOW_RESULT (Play Again / End Replay, what
    -- the match-end Tab brings up) only appears post-match.
    return top == FLOW_ENJOY or top == FLOW_RESULT
end
batch.FLOW_RESULT = FLOW_RESULT

-- REFramework menu open (suspected: while focused, game ignores simulated keys).
local function menu_open()
    return safe(function() return reframework:is_drawing_ui() end)
end

-- batch_log.json: each batch step for in-game diagnostics (events only, not per frame).
local function blog(event, extra)
    local e = { time = os.date("%H:%M:%S"), event = event, phase = batch.phase, opened = batch.opened,
        updates = batch.updates, menu_open = menu_open() }
    for k, v in pairs(extra or {}) do e[k] = v end
    batch.log[#batch.log + 1] = e
    while #batch.log > 300 do table.remove(batch.log, 1) end
    ensure_dir(BASE_DIR)
    pcall(json.dump_file, BASE_DIR .. "batch_log.json", { events = batch.log })
end

local function top_flow_type()
    local ufm = sdk.get_managed_singleton("app.UIFlowManager")
    local h = get_list_items(ufm and safe(function() return ufm:get_field("_Handles") end))[1]
    local p = h and safe(function() return h:get_field("<Param>k__BackingField") end)
    return p and select(2, type_name(p)) or nil
end
-- For the UI, outside this block.
batch.top_flow_type, batch.FLOW_INFO_ONLINE = top_flow_type, FLOW_INFO_ONLINE
batch.FLOW_LOCAL = "app.UICFNReplayTopTabLocal.FlowParam" -- Local Replays tab (screen probe, 2026-10-31)

local function keyboard_key_value(name)
    local td = sdk.find_type_definition("via.hid.KeyboardKey")
    for _, f in ipairs(td and safe(function() return td:get_fields() end) or {}) do
        if safe(function() return f:get_name() end) == name then
            return read_prim(safe(function() return f:get_data(nil) end))
        end
    end
end

-- Key object in app.InputManager._State._Keyboard._Keys (by Value field), cached by vk.
local function find_key(vk)
    local key = batch.key_obj[vk]
    if not key then
        local im = sdk.get_managed_singleton("app.InputManager")
        local keys = im and im:get_field("_State"):get_field("_Keyboard"):get_field("_Keys")
        local list = get_list_items(keys)
        if #list == 0 then
            for i = 0, (safe(function() return keys:get_size() end) or 0) - 1 do
                list[#list + 1] = safe(function() return keys:get_element(i) end)
            end
        end
        for _, k in ipairs(list) do
            if read_prim(safe(function() return k:get_field("Value") end)) == vk then key = k end
        end
        if not key then
            if not batch.key_missing then
                batch.key_missing = true
                blog("key object not found", { vk = vk, keys_type = select(2, type_name(keys)), keys_count = #list })
            end
            return
        end
        batch.key_obj[vk] = key
        blog("key object found", { vk = vk, keys_type = select(2, type_name(keys)), keys_count = #list })
    end
    return key
end

-- Runs in app.InputState.Update post-hook, one step per Update, imitating a real key
-- (keyboard_probe.json, 2026-10-29): Flags 11 on press frame, 1 while held, 4 on release,
-- always with TriggerFrame = args[4] of the press Update. The menu ignored 11 for only 1 frame.
local function inject_key()
    local vk = batch.active_vk
    local key = find_key(vk)
    if not key then
        -- Never leave active_vk stuck: batch_tick/manual_tick both wait on
        -- it, so one unfindable key object (e.g. W) silently blocked every
        -- later speed/win press until the 10s timeout, round after round.
        batch.active_vk = nil
        batch.key_bad = batch.key_bad or {}
        if not batch.key_bad[vk] then
            batch.key_bad[vk] = true
            blog("key object missing, press abandoned", { vk = vk })
        end
        return
    end
    local s = batch.press_step or 0
    local flags
    if s == 0 then
        batch.press_frame, flags = batch.update_frame, KEY_FLAG_TRIGGER
    elseif s <= FAV_HOLD_UPDATES then
        flags = KEY_FLAG_HOLD
    else
        flags = KEY_FLAG_RELEASE
    end
    batch.press_flags = flags
    key:set_field("Flags", flags)
    if batch.press_frame then key:set_field("TriggerFrame", batch.press_frame) end
    -- Keyboard summary (IsAny / IsAnyDigital*): suspected game only reads the device
    -- with input; real key updates summary, simulated key only changed the Key.
    local kb = batch.kb_obj
    if not kb then
        local im = sdk.get_managed_singleton("app.InputManager")
        kb = im and im:get_field("_State"):get_field("_Keyboard")
        batch.kb_obj = kb
    end
    if kb then
        pcall(function() kb:set_field("IsAny", true) end)
        for _, name in ipairs({ "IsAnyDigital", "IsAnyDigitalAll" }) do
            pcall(function() kb:set_field(name, (math.tointeger(read_prim(kb:get_field(name))) or 0) | flags) end)
        end
    end
    batch.press_step = s + 1
    if s > FAV_HOLD_UPDATES then batch.active_vk = nil end -- released: game clears it next Update
end

-- installed on first batch/manual use; idle otherwise (active_vk nil)
local function install_key_hooks()
    if batch.hooks then return end
    local st = sdk.find_type_definition("app.InputState")
    local upd = st and safe(function() return st:get_method("Update") end)
    if not upd then error("app.InputState.Update not found", 0) end
    sdk.hook(upd, function(args)
        batch.update_frame = safe(function() return sdk.to_int64(args[4]) end) or batch.update_frame
    end, function(r)
        batch.updates = batch.updates + 1
        if batch.active_vk then
            local ok, err = pcall(inject_key)
            if not ok and not batch.inject_error then
                batch.inject_error = true
                blog("inject error", { error = tostring(err) })
            end
        end
        return r
    end)
    local kb = sdk.find_type_definition("app.InputDeviceStateKeyboard")
    local gd = kb and safe(function() return kb:get_method("GetDigital") end)
    if gd then
        sdk.hook(gd, function(args) end, function(r)
            if not batch.active_vk then return r end
            local ok, out = pcall(function()
                local key = sdk.to_managed_object(r)
                if key and read_prim(key:get_field("Value")) == batch.active_vk then
                    key:set_field("Flags", batch.press_flags or KEY_FLAG_TRIGGER)
                    return sdk.to_ptr(key)
                end
            end)
            return ok and out or r
        end)
    end
    batch.hooks = true
end

function stop_batch(msg)
    batch.active, batch.active_vk, batch.keys = false, nil, {}
    batch.last_msg = msg
    blog("stop", { reason = msg })
    notify("favorites: " .. msg)
end

-- since: last key (retry base); started: phase start (timeout base).
local function set_phase(p, top)
    batch.phase, batch.since, batch.started, batch.settle, batch.retries = p, os.time(), os.time(), 0, 0
    batch.stall_logged = nil -- one "stall?" log line per phase (see batch_tick)
    blog("phase", { top = top })
end

-- queued keys: { vk, wait } (frames before pressing)
local function queue_keys(...)
    for i, vk in ipairs({ ... }) do batch.keys[#batch.keys + 1] = { vk = vk, wait = i == 1 and 0 or FAV_KEY_GAP } end
end
-- End Replay selection: S moves cursor Play Again -> End Replay, F confirms.
-- Gap = FAV_KEY_GAP (20f), the initial Offline Vault timing
-- (queue_keys(vk_down, vk_confirm) after FAV_SETTLE_FRAMES settle);
-- reverted from 45f per user direction to use the Vault base timing
-- for move-to-next-replay (2026-12-13).
local END_CONFIRM_GAP = FAV_KEY_GAP
local function queue_end_replay()
    batch.keys[#batch.keys + 1] = { vk = batch.vk_down, wait = 0 }
    batch.keys[#batch.keys + 1] = { vk = batch.vk_confirm, wait = END_CONFIRM_GAP }
end

-- Game itself confirms the fight is a replay (required before pressing W during fight).
local function is_replay_flow()
    local mgr = sdk.get_managed_singleton("app.BattleReplayDataManager")
    return mgr and safe(function() return mgr:call("get_IsReplayFlow") end) == true
end

-- Speed up replay: measure speed by fight frames (stage_timer) per drawn frame
-- in FAV_SPEED_WINDOW windows, and press W while below target. Measuring instead
-- of counting presses covers speed carried over from the previous replay.
local function speed_tick(fight)
    local st = safe(function() return gBattle:get_field("Game"):get_data(nil).stage_timer end)
    if fight ~= 4 then batch.speed_w, batch.speed_start_wait = nil, nil; batch.speed_prev_fight = fight; return end
    if batch.speed_prev_fight ~= 4 then
        -- New round: game may reset replay speed and the 8-press cap from
        -- round 1 must not starve later rounds.
        batch.start_speed_pressed, batch.speed_presses, batch.speed_w = nil, 0, nil
    end
    batch.speed_prev_fight = 4
    if batch.key_bad and batch.vk_speed and batch.key_bad[batch.vk_speed] then return end
    if not batch.start_speed_pressed then
        -- First W at fight_st 4 entry: demo skip done AND intro ended.
        -- Intro accepts no replay control, so no W behind the Tab.
        if not batch.vk_speed then blog("speed: no vk_speed (Max speed off?)"); return end
        batch.start_speed_pressed, batch.speed_start_wait = true, nil
        batch.speed_presses = (batch.speed_presses or 0) + 1
        blog("speed (round start)", { press = batch.speed_presses })
        batch.keys[#batch.keys + 1] = { vk = batch.vk_speed, wait = 0, in_replay = true }
        batch.speed_w = nil -- measurement window starts after this press
        return
    end
    if not st then batch.speed_w = nil; return end
    local w = batch.speed_w
    if not w or st < w.st0 then batch.speed_w = { st0 = st, ticks = 0 }; return end
    w.ticks = w.ticks + 1
    if w.ticks < FAV_SPEED_WINDOW then return end
    local mult = (st - w.st0) / w.ticks
    batch.speed_w = { st0 = st, ticks = 0 }
    batch.speed_mult = mult
    if mult >= FAV_SPEED_TARGET * 0.75 then return end
    if (batch.speed_presses or 0) >= FAV_SPEED_MAX_PRESSES then return end
    batch.speed_presses = (batch.speed_presses or 0) + 1
    blog("speed", { mult = mult, press = batch.speed_presses })
    batch.keys[#batch.keys + 1] = { vk = batch.vk_speed, wait = 0, in_replay = true }
    batch.speed_w = nil -- next measurement starts after the press
end

local function speed_report()
    if batch.speed_mult then blog("speed at the end", { mult = batch.speed_mult, presses = batch.speed_presses }) end
end

-- Favorite already done in batch mode: captured replay file exists.
function favorite_done(id) return captured_path(id) ~= nil end

-- Next favorite to play after `from`: not done and not tried in this batch.
local function next_target(from)
    for i = from, #batch.ids do
        local id = batch.ids[i]
        if not batch.tried[id] and (batch.overwrite or not favorite_done(id)) then return i end
    end
end

-- Simulated key sometimes does not register (first F in list did not open details):
-- like rkaganda, repeat while the screen does not change.
local function retry(keys_fn)
    if batch.retries >= FAV_MAX_RETRIES or os.time() - batch.since < FAV_RETRY_SECONDS then return end
    batch.retries = batch.retries + 1
    blog("retry", { n = batch.retries })
    keys_fn()
end

-- Favorites batch: single replay or all pending favorites.
local function start_favorites_batch(single_id)
    if batch.active then return end
    if in_battle() then error("leave the match first", 0) end
    local top = top_flow_type()
    if top == batch.FLOW_LOCAL then error("this is Local Replays; open Favorites", 0) end
    if not top or not top:find("Replay") or top == FLOW_INFO_ONLINE then
        error("open Replay > Favorites in the game first, then click again", 0)
    end
    local n = scan_favorites()
    if n == 0 then error("no replays found on this screen: wait for the list to load and click again", 0) end
    -- Single capture follows Overwrite checkbox too.
    -- Batch skips captured favorites unless Overwrite is enabled.
    local overwrite = cfg.overwrite
    local missing = 0
    for _, f in ipairs(favorites.list) do
        if (overwrite or not favorite_done(f.replay_id)) and (not single_id or f.replay_id == single_id) then missing = missing + 1 end
    end
    if missing == 0 then
        state.status = "already captured (enable Overwrite captured to recapture; recapture loses comments/favorite/review/video in the old file)"
        return
    end
    local down, confirm = keyboard_key_value(cfg.fav_keys.down), keyboard_key_value(cfg.fav_keys.confirm)
    if not (down and confirm) then error("keys not found: " .. cfg.fav_keys.down .. "/" .. cfg.fav_keys.confirm, 0) end
    local speed = cfg.speed and keyboard_key_value(cfg.fav_keys.speed) or nil
    if cfg.speed and not speed then error("key not found: " .. tostring(cfg.fav_keys.speed), 0) end
    install_key_hooks()
    batch.vk_down, batch.vk_confirm, batch.vk_speed = down, confirm, speed
    -- Leave replay after capture (2026-10-31): without keys, it watches to the end.
    -- W also moves up in list when mouse left cursor below the favorite (2026-10-31).
    batch.vk_pause = keyboard_key_value(cfg.fav_keys.pause) or keyboard_key_value("Esc")
    batch.vk_up, batch.exit = keyboard_key_value(cfg.fav_keys.up), nil
    batch.vk_skip = (cfg.skip_intro or cfg.skip_end) and keyboard_key_value(cfg.fav_keys.skip) or nil
    batch.focus_fixes, batch.focus_at_open = 0, nil
    batch.ids, batch.index_of, batch.tried = {}, {}, {}
    if single_id then for _, f in ipairs(favorites.list) do if f.replay_id ~= single_id then batch.tried[f.replay_id] = true end end end
    for i, f in ipairs(favorites.list) do batch.ids[i] = f.replay_id; batch.index_of[f.replay_id] = i end
    -- User leaves cursor on the first favorite.
    batch.list_type, batch.target, batch.opened, batch.cursor = top, missing, 0, 1
    -- Batch capture does not touch cfg.enabled / manual checkbox.
batch.single_id, batch.overwrite = single_id, overwrite
    batch.active, batch.keys, batch.last_msg = true, {}, nil
    batch.key_missing, batch.inject_error, batch.last_played = nil, nil, nil
    batch.checked_seq = state.online_seq -- online replays before batch do not count
    batch.repeats, batch.played_index = 0, nil
    blog("start", { single = single_id, list_type = top, favorites = n, missing = missing, vk_down = down, vk_confirm = confirm,
        vk_pause = batch.vk_pause, vk_up = batch.vk_up,
        fight_st = state.last_fight_st, in_replay = state.in_replay })
    set_phase("list", top)
state.status = string.format("favorites: %d of %d to capture. Close menu (Insert); only rewind stops the batch.", missing, n)
end

-- Replay downloaded by game (AddReplayData ID) says where cursor really is.
local function check_played()
    local id = state.last_online_id
    if not id or state.online_seq == batch.checked_seq then return end
    batch.checked_seq = state.online_seq
    local p = batch.index_of[id]
    blog("played", { replay_id = id, index = p, expected = batch.target_index })
    -- In game (2026-10-29) cursor stays where it was when returning from replay, but first
    -- list keys were lost: same favorite played again. Position comes from ID; 2 repeats stop.
    if id == batch.last_played then
        batch.repeats = (batch.repeats or 0) + 1
        if batch.repeats >= 2 then
            return stop_batch("stopped: the cursor did not move (" .. id .. " played 3 times)")
        end
        blog("same favorite again (keys lost)", { repeats = batch.repeats })
    else
        batch.repeats = 0
    end
    batch.last_played = id
    batch.tried[id] = true
    if p then batch.cursor, batch.played_index = p, p end
    -- Game cursor must match played favorite; if not (list scrolled?), stop.
    local f = batch.focus_at_open
    batch.focus_at_open, batch.focus_fixes = nil, 0
    if f and p and f + 1 ~= p then
        blog("cursor index mismatch", { focus = f, played_index = p })
        return stop_batch("stopped: the list cursor (" .. (f + 1) .. ") does not match the played favorite (" .. p .. ")")
    end
end

-- Leave replay after capture.
-- Esc opens Replay Menu (cursor on Change Playback Round), W moves up/wraps to End Replay, F confirms;
-- game returns directly to favorites list (screen probe, 2026-10-31). If screen does not match, give up and
-- watch to the end. Returns true while handling exit.
batch.PAUSE_MENU = "app.esports.UIReplayPauseMenu.Param"

-- Favorites list cursor position (0 = first), read from game: mouse over list moves cursor.
-- Cursor probe (2026-10-31): <Param>._ReplayList.get_FocusIndex() and _ScrollList.get_SelectedIndex()
-- track S, W, and mouse. nil outside list or if game changes (batch falls back to counting keys).
function batch.focus_index()
    local ufm = sdk.get_managed_singleton("app.UIFlowManager")
    local h = get_list_items(ufm and safe(function() return ufm:get_field("_Handles") end))[1]
    local p = h and safe(function() return h:get_field("<Param>k__BackingField") end)
    if not p or select(2, type_name(p)) ~= batch.list_type then return nil end
    local rl = safe(function() return p:get_field("_ReplayList") end)
    local f = rl and read_prim(safe(function() return rl:call("get_FocusIndex") end))
    return math.type(f) == "integer" and f >= 0 and f or nil
end

function batch.exit_failed(why)
    batch.exit.failed = true
    blog("exit failed, watching to the end", { reason = why })
    return false
end

-- Round-win Tab trigger is state-based first: winner entering a DEM_WIN*
-- action (DEM_WIN_03_long-like; proof capture DEM_WIN_04 at fight_st 6,
-- 161f after fight_st 5 entry) marks the demo action starting, but skip
-- is NOT accepted right at demo start: +10f still paused in-game. Tab
-- 30 game frames after DEM_WIN* is first seen.
-- When action names are available DEM_WIN is the ONLY trigger: no
-- frame-count fallback at all. Batch log 2026-12-13: fallback_cap at
-- elapsed 200f fight_st 5 paused, DEM_WIN_03_long only appeared later
-- (dem_win press at fight_st 6 after recovery) -- DEM_WIN can start
-- after 200f of segment elapsed, so any cap press can pause. If
-- DEM_WIN is never seen, no Tab: the demo plays out.
-- Fallback when action names are unavailable (no session / names table
-- empty): 185f from segment entry AND loser down (act_st=34), cap 200f.
-- 180f was still a bit early, 210f overshot segment 5+6 (~203f total)
-- into the next round / stage_timer reset and never fired, 190f left
-- <2 drawn frames margin at max speed before queued-Tab fight 5/6
-- validation could drop it; pause-menu recovery covers the early case;
-- worst case the demo ends on its own first and nothing is skipped.
-- Segment 5 lasts 148..198f, so the press
-- often lands in fight_st 6 -- that IS the round-win press, counted once:
-- there is no separate between-rounds (6) Tab, nothing left to skip after
-- the win demo (in-game report; the extra 6 press screwed up the flow).
-- Match win (7): 15f after entry; see exit_tick/manual_tick for why the
-- 7 press must not be revalidated against replay-flow state.
local WIN_SKIP_DELAY = { [5] = 185, [7] = 15 }
local WIN_DEMO_DELAY = 30 -- game frames after DEM_WIN* first seen (+10 still paused)
local WIN_FALLBACK_CAP = 200 -- no-names fallback cap only (never with names)
local function win_names_available()
    local acts = state.session and state.session.actions
    if not acts then return false end
    for _, tbl in ipairs(acts) do
        if tbl and tbl.names and (tbl.count or 0) > 0 then return true end
    end
    return false
end
local function win_skip_segment(fight)
    if fight == 5 or fight == 6 then return 5 end -- one round-end demo
    if fight == 7 then return 7 end
    return nil
end
local function win_skip_ready(owner, fight)
    local seg = win_skip_segment(fight)
    if not seg then return false end
    local st = state.last_stage_timer
    if owner.skip_stage_fight ~= seg then
        owner.skip_stage_fight, owner.skip_stage0, owner.skip_wait = seg, st, 0
        owner.skip_trigger, owner.skip_action, owner.skip_elapsed = nil, nil, nil
        owner.skip_demo_after, owner.skip_names = nil, nil
    end
    owner.skip_wait = (owner.skip_wait or 0) + 1
    -- State trigger (round win only): DEM_WIN* seen this round -> Tab
    -- WIN_DEMO_DELAY game frames later. A stage_timer reset after the
    -- demo action means the demo is already over; press now (validation
    -- drops it if we already left fight_st 5/6).
    if seg == 5 and state.win_demo and state.win_demo.round == state.current_round then
        owner.skip_names = true
        if owner.win_demo_hold_until and st and st < owner.win_demo_hold_until then
            return false -- re-armed after an early-Tab pause: wait longer
        end
        if st and st >= state.win_demo.stage then
            owner.skip_elapsed = st - (owner.skip_stage0 or st)
            owner.skip_demo_after = st - state.win_demo.stage
            if owner.skip_demo_after >= WIN_DEMO_DELAY then
                owner.skip_trigger, owner.skip_action = "dem_win", state.win_demo.action
                return true
            end
            return false
        end
        -- stage_timer reset after DEM_WIN: demo already over / next
        -- segment; pressing now risks pausing, so do not press.
        return false
    end
    -- stage_timer can freeze at match end; drawn-frame fallback for seg 7
    -- (initial Lua pressed after a few drawn frames at fight_st 7)
    if seg == 7 and owner.skip_wait >= 12 then return true end
    local delay = WIN_SKIP_DELAY[seg] or 60
    if st and owner.skip_stage0 and st >= owner.skip_stage0 then
        local elapsed = st - owner.skip_stage0
        owner.skip_elapsed = elapsed -- for the skip-press log line
        if seg == 5 then
            owner.skip_names = win_names_available()
            if owner.skip_names then
                -- DEM_WIN only: wait for the state trigger above, however
                -- long the segment runs. No cap press (see header: cap
                -- at 200f paused, DEM_WIN came later). DEM_WIN never
                -- seen = no Tab, demo plays out.
                return false
            end
            if elapsed >= WIN_FALLBACK_CAP or (elapsed >= delay and state.demo_down) then
                owner.skip_trigger = "fallback_frames_no_names"
                return true
            end
            return false
        end
        return elapsed >= delay
    end
    if seg == 5 and st and owner.skip_stage0 and st < owner.skip_stage0 then
        owner.skip_names = win_names_available()
        if owner.skip_names then return false end -- demo over, no DEM_WIN: do not press
        if state.demo_down or owner.skip_wait >= 30 then -- stage_timer reset: demo already over
            owner.skip_trigger = "fallback_reset_no_names"
            return true
        end
        return false
    end
    if seg == 5 and win_names_available() then return false end -- DEM_WIN only, see above
    return owner.skip_wait >= math.max(12, delay // 4) -- fallback, stage_timer unavailable
end
batch.win_skip_ready = win_skip_ready
batch.win_skip_segment = win_skip_segment

-- Final round? The round-end Tab must NOT fire on the match-deciding
-- round: there it opens the replay menu and pauses (in-game report), and
-- the fight_st 7 match-end Tab is the only press wanted. Non-final rounds
-- keep the press. Decided from meta round_results (length = rounds
-- actually played, last non-zero entry = final round, 0-based like
-- RoundNo); no meta (local replay) = old behavior, press fires.
local function match_decided()
    local meta = state.session and state.session.meta
    if not (meta and meta.players) then
        local id = (state.session and state.session.replay_id) or batch.last_played
        for _, f in ipairs(favorites.list) do
            if f.replay_id == id and f.meta and f.meta.players then meta = f.meta break end
        end
    end
    if not (meta and meta.players) then return false end
    local final_idx = nil
    for _, pl in ipairs(meta.players) do
        for i, r in ipairs(pl.round_results or {}) do
            if r and r ~= 0 then final_idx = math.max(final_idx or 0, i - 1) end
        end
    end
    return final_idx ~= nil and (state.current_round or 0) >= final_idx
end
batch.match_decided = match_decided

function batch.exit_tick(top, fight, replay)
    if not batch.vk_skip or not replay or #batch.keys > 0 then return false end
    -- one Tab per demo: fight_st 2/3 intro (round 1 only), 5/6 round-end
    -- KO/win pose (single press, may land in 6; no separate 6 press),
    -- 7 match-end demo. Fight frames are fight_st 4 only, so pressing at
    -- 5+ cannot drop fight frames.
    if fight ~= batch.skip_fight then
        batch.skip_fight, batch.skip_wait = fight, 0
        if fight == 4 then
            -- intro_skipped NOT reset: intro Tab is round 1 only. The
            -- 210f win-demo Tab already transitions to round 2; a second
            -- intro Tab at round 2 start was the extra Tab. Reset per
            -- replay in to_replay instead.
            -- a successful win-pose Tab can jump straight to the next round,
            -- bypassing fight_st 6; without this reset win_skip_state stays 5
            -- and the next round's win skip is blocked (and its stage_timer
            -- origin would be last round's, firing immediately)
            batch.win_skip_state, batch.skip_stage_fight, batch.win_tab_pressed, batch.win_demo_hold_until = nil, nil, nil, nil
        end
    end
    if cfg.skip_intro and not batch.intro_skipped and (fight == 2 or fight == 3)
        and is_replay_flow() then
        batch.intro_skipped = true
        batch.keys[#batch.keys + 1] = { vk = batch.vk_skip, wait = 0, in_replay = false, skip_intro = true }
        blog("skip demo", { fight_st = fight })
        return true
    end
    local seg = win_skip_segment(fight)
    if cfg.skip_end and seg and batch.win_skip_state ~= seg then
        -- final round: no round-end Tab (pauses via menu); match-end
        -- fight_st 7 Tab only. Hold end-screen keys meanwhile.
        if seg == 5 and match_decided() then return true end
        if not win_skip_ready(batch, fight) then return true end -- hold end-screen keys meanwhile
        -- Match-end (7) press: do NOT require is_replay_flow(). By fight_st 7
        -- the replay flow is already ending (FlowMap/endReplay move first),
        -- so revalidating dropped the press and the end-replay UI never
        -- came up (worked in the initial Lua, which pressed at 7 without
        -- this check; broken even at 20f after revalidation was added).
        -- Round-end (5/6) press keeps the replay-flow check.
        if seg ~= 7 and not is_replay_flow() then return false end
        batch.win_skip_state = seg
        if seg == 5 then batch.win_tab_pressed, batch.win_tab_at = true, batch.updates end
        batch.keys[#batch.keys + 1] = { vk = batch.vk_skip, wait = 0, in_replay = false,
            skip_win = true, match_end = seg == 7 }
        blog("skip win demo", { fight_st = fight, seg = seg,
            trigger = batch.skip_trigger, action = batch.skip_action,
            elapsed = batch.skip_elapsed, demo_after = batch.skip_demo_after,
            names_available = batch.skip_names, demo_down = state.demo_down,
            round = state.current_round })
        return true
    end
    return false
end

function batch_tick()
    if not batch.active then return end
    -- Physical keys do NOT stop the batch: manual Tab/W/Esc-pause/alt-tab
    -- help is allowed. Only a rewind invalidates (rewind_check in on_frame
    -- discards the session and stops the batch); Stop batch button remains.
    -- Key in progress (press, hold, release: one step per Update); unfinished after timeout = abandon.
    if batch.active_vk then
        batch.press_age = (batch.press_age or 0) + 1
        if batch.press_age <= 90 then return end
        blog("press timeout", { vk = batch.active_vk, step = batch.press_step, age = batch.press_age })
        batch.active_vk, batch.press_age = nil, 0
    end
    local top = top_flow_type()
    local fight = state.last_fight_st or 0
    local replay = get_flowmap_id() == 10
    -- 7 = match end: when leaving replay FlowMap may change before fight_st zeroes.
    -- Leaving via End Replay changes FlowMap before fight_st zeroes (probe, 2026-10-31).
    local ex = batch.exit
    local leaving = ex and (ex.step == "confirm" or (ex.left_at and os.time() - ex.left_at <= 10))
    if fight ~= 0 and fight ~= 7 and not replay and not leaving then
        return stop_batch("stopped: a match that is not a replay started")
    end

    if #batch.keys > 0 then
        local k = batch.keys[1]
        if k.wait > 0 then k.wait = k.wait - 1; return end
        if k.in_replay then
            -- W during fight: only if still replay (FlowMap, fight_st 4, game confirms).
            if not (replay and fight == 4) then -- W: fight only (demo is skippable, intro is not; no replay control until intro ends)
                table.remove(batch.keys, 1)
                blog("speed key dropped", { fight_st = fight })
                return
            end
        elseif k.skip_intro then
            if not (replay and fight >= 2 and fight <= 4 and is_replay_flow()) then
                table.remove(batch.keys, 1); blog("skip demo key dropped", { fight_st = fight }); return
            end
        elseif k.skip_win then
            -- match-end press exempt from replay/flow revalidation (see
            -- exit_tick): only require we are still at fight_st 7
            local ok = (k.match_end and fight == 7)
                or (not k.match_end and replay and fight >= 5 and fight <= 6 and is_replay_flow())
            if not ok then
                table.remove(batch.keys, 1); blog("skip win key dropped", { fight_st = fight }); return
            end
        elseif k.pause_close then
            -- Esc closing a replay menu our own early Tab opened (see
            -- playing phase); only valid while that menu is still up
            if top ~= batch.PAUSE_MENU then
                table.remove(batch.keys, 1)
                blog("pause-close key dropped", { top = top, fight_st = fight })
                return
            end
        elseif k.exit and k.only_closed and top == batch.PAUSE_MENU then
            table.remove(batch.keys, 1)
            blog("skip key not needed, the replay menu is open", { top = top })
            return
        elseif k.exit then
            -- Replay exit: Esc/Tab only with replay fight on screen; W/F (and closing Esc) only in Replay Menu.
            local screen_ok = (k.exit == "hud" and fight == 4 and top ~= batch.PAUSE_MENU)
                or (k.exit == "intro" and fight >= 2 and fight <= 4 and top ~= batch.PAUSE_MENU)
                or (k.exit == "menu" and top == batch.PAUSE_MENU)
            if not (replay and is_replay_flow() and screen_ok) then
                batch.keys = {}
                if batch.exit then batch.exit.failed = true end
                blog("exit key dropped", { top = top, fight_st = fight, kind = k.exit })
                return
            end
        else
            if batch.end_screen(top) and fight >= 2 and fight <= 6 then
                -- Stale S/F (or list key) while the replay is still
                -- playing under the UIEnjoy HUD: drop it, never press
                -- down/confirm into the fight.
                table.remove(batch.keys, 1)
                blog("end/list key dropped: replay still playing",
                    { vk = k.vk, top = top, fight_st = fight })
                return
            end
            -- In capture sequence, only on replay end screen.
            local allowed = (batch.end_screen(top) and batch.finished)
                or (top == batch.list_type or top == FLOW_INFO_ONLINE)
            -- fight_st can stay 7 (match end) after returning to the list
            -- if the game does not zero it in menus. Exempt 7 here like
            -- the non-replay guard above; without this
            -- the first Down toward the next favorite stopped the batch
            -- with "unexpected screen" on the list itself.
            if not allowed or (fight ~= 0 and fight ~= 7 and not batch.end_screen(top)) then
                return stop_batch(string.format(
                    "stopped: unexpected screen %s (fight_st=%s, phase=%s)",
                    tostring(top), tostring(fight), tostring(batch.phase)))
            end
            -- F in list: recheck cursor immediately (mouse may have moved it); wrong = recalculate.
            if k.check_focus then
                local f = batch.focus_index()
                if f and f + 1 ~= k.check_focus then
                    local fid = batch.ids[f + 1]
                    if fid and not batch.tried[fid] and (batch.overwrite or not favorite_done(fid)) then
                        blog("cursor on another pending favorite, accepting it", { focus = f, replay_id = fid })
                        batch.cursor, batch.target_index, k.check_focus = f + 1, f + 1, f + 1
                        batch.focus_at_open = f
                    else
                    batch.keys, batch.focus_fixes = {}, (batch.focus_fixes or 0) + 1
                    blog("cursor moved", { focus = f, target = k.check_focus, fixes = batch.focus_fixes })
                    if batch.focus_fixes > FAV_MAX_RETRIES then
                        return stop_batch("stopped: the list cursor keeps moving (mouse over the list?)")
                    end
                    set_phase("list")
                    return
                    end
                end
                batch.focus_at_open = f
            end
        end
        batch.active_vk, batch.press_step, batch.press_started, batch.press_age = k.vk, 0, os.time(), 0
        blog("press", { vk = k.vk, top = top })
        table.remove(batch.keys, 1)
        if #batch.keys == 0 then batch.since = os.time() end
        return
    end

    local elapsed = os.time() - batch.started
    local function settled()
        batch.settle = batch.settle + 1
        return batch.settle >= FAV_SETTLE_FRAMES
    end
    local p = batch.phase
    -- diagnostics: one log line if a navigation phase sits >10s, so a
    -- stalled batch leaves its screen/fight/cursor state in batch_log.json
    if elapsed > 10 and not batch.stall_logged
        and (p == "list" or p == "to_info" or p == "info" or p == "to_list") then
        batch.stall_logged = true
        blog("stall?", { top = top, fight_st = fight, replay = replay,
            finished = batch.finished, opened = batch.opened,
            played_index = batch.played_index, cursor = batch.cursor,
            target_index = batch.target_index, focus = batch.focus_index() })
    end
    if p == "list" then
        if top ~= batch.list_type then
            if elapsed > FAV_TIMEOUT_SCREEN then stop_batch("stopped: unexpected screen " .. tostring(top)) end
            return
        end
        if not settled() then return end
        -- Returning from replay, list ignores keys briefly (in game, ~1 to 2 s).
        if batch.opened > 0 and elapsed < FAV_LIST_SETTLE_SECONDS then return end
        -- Safety lock: without ID check, batch could repeat forever.
        if batch.opened >= #batch.ids + 3 then return stop_batch("stopped: too many plays") end
        local t = next_target(batch.played_index and batch.played_index + 1 or 1)
        if not t then
            blog("no next target", { played_index = batch.played_index,
                ids = #batch.ids, overwrite = batch.overwrite })
            return stop_batch(string.format("done: %d favorites played", batch.opened))
        end
        -- Mouse over list moves cursor: real position comes from game (get_FocusIndex, 0 = first).
        local f = batch.focus_index()
        if f then batch.cursor = f + 1 end
        -- Move down (or up) to next uncaptured favorite (skip captured) and open it.
        local keys = {}
        if t < batch.cursor and not batch.vk_up then
            return stop_batch("stopped: the cursor is below the next favorite (key " .. cfg.fav_keys.up .. " not found)")
        end
        for _ = 1, t - batch.cursor do keys[#keys + 1] = batch.vk_down end
        for _ = 1, batch.cursor - t do keys[#keys + 1] = batch.vk_up end
        keys[#keys + 1] = batch.vk_confirm
        queue_keys(table.unpack(keys))
        batch.keys[#batch.keys].check_focus = t
        blog("target", { index = t, replay_id = batch.ids[t], focus = f,
            cursor = batch.cursor, played_index = batch.played_index,
            downs = math.max(0, t - batch.cursor),
            ups = math.max(0, batch.cursor - t) })
        batch.cursor, batch.target_index = t, t
        set_phase("to_info")
    elseif p == "to_info" then
        if top == FLOW_INFO_ONLINE then set_phase("info")
        elseif elapsed > FAV_TIMEOUT_SCREEN then stop_batch("stopped: the replay details did not open")
        elseif top == batch.list_type then
            retry(function()
                queue_keys(batch.vk_confirm)
                batch.keys[#batch.keys].check_focus = batch.target_index
            end)
        end
    elseif p == "info" then
        if not settled() then return end
        queue_keys(batch.vk_confirm)
        batch.opened = batch.opened + 1
        batch.finished, batch.saw_fight, batch.session_seen = false, nil, nil
        state.status = string.format("favorites: %d/%d downloading...", batch.opened, batch.target)
        set_phase("to_replay")
    elseif p == "to_replay" then
        check_played()
        if not batch.active then return end
        -- fight ~= 7: a stale match-end fight_st from the previous replay
        -- must not count as this replay having started
        if replay and fight ~= 0 and fight ~= 7 then
            state.status = string.format("favorites: %d/%d capturing", batch.opened, batch.target)
            batch.speed_presses, batch.speed_w, batch.speed_mult = 0, nil, nil
            batch.end_top, batch.finished_at, batch.exit, batch.intro_skipped = nil, nil, nil, nil
            batch.finished, batch.saw_fight, batch.session_seen = false, nil, nil
            batch.start_speed_pressed, batch.speed_start_wait = nil, nil
            batch.speed_presses, batch.speed_mult = 0, nil
            batch.skip_fight, batch.skip_wait, batch.win_skip_state = nil, 0, nil
            batch.pause_recovering = nil
            set_phase("playing")
        elseif elapsed > FAV_TIMEOUT_DOWNLOAD then stop_batch("stopped: the replay did not start")
        elseif top == FLOW_INFO_ONLINE then
            retry(function() queue_keys(batch.vk_confirm) end)
        end
    elseif p == "playing" then
        check_played()
        if not batch.active then return end
        if fight >= 2 and fight <= 6 then batch.saw_fight = true end
        if state.capturing then batch.session_seen = true end
        -- Real match end only. UIEnjoy during fight_st 2-6 is the
        -- replay HUD, not the end screen (see batch.end_screen).
        if fight == 7 or top == batch.FLOW_RESULT
            or (batch.saw_fight and fight == 0 and not replay and not state.in_replay) then
            if not batch.finished then
                blog("match over", { top = top, fight_st = fight, replay = replay,
                    session_seen = batch.session_seen })
            end
            batch.finished, batch.finished_at = true, batch.finished_at or os.time()
        end
        -- Our own win-demo Tab landed too early and opened the replay
        -- menu instead of skipping: close it with Esc and re-arm the skip
        -- (full delay again; worst case the demo ends on its own). Only
        -- when the menu appeared shortly after our Tab: a later menu is
        -- the user pausing manually, which is allowed help -- leave it,
        -- and do not queue speed/skip keys into the menu (W would move
        -- its cursor).
        if top == batch.PAUSE_MENU and batch.win_tab_pressed
            and batch.updates - (batch.win_tab_at or 0) < 180 then
            if not batch.pause_recovering and batch.vk_pause then
                batch.pause_recovering = true
                batch.win_skip_state, batch.skip_stage_fight = nil, nil
                -- DEM_WIN trigger is already satisfied; hold the re-armed
                -- press 60 game frames so it does not pause again at once
                batch.win_demo_hold_until = (state.last_stage_timer or 0) + 60
                blog("pause menu after skip Tab, closing and re-arming",
                    { fight_st = fight, round = state.current_round })
                batch.keys[#batch.keys + 1] = { vk = batch.vk_pause, wait = 0, pause_close = true }
            end
            return
        end
        if top == batch.PAUSE_MENU then
            if not batch.pause_top_logged then
                batch.pause_top_logged = true
                blog("pause menu top during playing (user pause, holding automation)",
                    { fight_st = fight, round = state.current_round })
            end
            return
        end
        if top ~= batch.PAUSE_MENU then batch.pause_top_logged = nil end
        batch.pause_recovering = nil
        if fight ~= 4 then batch.speed_prev_fight = fight end
        if batch.vk_speed and replay and fight == 4 then batch.speed_tick(fight) end
        if batch.exit_tick(top, fight, replay) then return end
        -- Record post-fight screen (in game, 2026-10-30, vault backup did not show
        -- UIEnjoy at end and sequence stopped on the first).
        if batch.finished and top ~= batch.end_top then
            batch.end_top = top
            blog("end screen", { top = top, fight_st = fight, replay = replay, menu = menu_open() })
        end
        -- S,F only after real match end (batch.finished above) AND an
        -- end-type screen. Never on UIEnjoy alone during playback:
        -- S is vk_down and F is confirm, pressing them mid-fight does
        -- not end the replay and strands the batch in to_list.
        if batch.finished and batch.end_screen(top)
            and not (fight >= 2 and fight <= 6) then
            if not settled() then return end
            speed_report()
            blog("queue end replay (S,F)", { top = top, fight_st = fight })
            queue_end_replay()
            set_phase("to_list")
        elseif batch.saw_fight and top == batch.list_type then
            -- Already back on the list (end UI bypassed): go straight
            -- to next-target selection instead of timing out.
            blog("back on list during playing", { fight_st = fight })
            set_phase("list")
        elseif elapsed > FAV_TIMEOUT_REPLAY then stop_batch("stopped: the replay did not end") end
    elseif p == "to_list" then
        if replay and fight >= 2 and fight <= 6 then
            -- False end (UIEnjoy HUD): replay still playing. Do not
            -- press confirm into the fight; resume playing phase so
            -- speed-up / win-skip / real end detection run again.
            blog("to_list during fight, resuming playing", { top = top, fight_st = fight })
            batch.finished, batch.keys = false, {}
            set_phase("playing")
        elseif top == batch.list_type then set_phase("list")
        elseif top == FLOW_INFO_ONLINE then stop_batch("stopped: went back to the replay details, not the list")
        elseif elapsed > FAV_TIMEOUT_SCREEN then stop_batch("stopped: did not go back to the list")
        -- Offline Vault to_list retry: S+F again (queue_keys gap
        -- FAV_KEY_GAP), retry every FAV_RETRY_SECONDS up to
        -- FAV_MAX_RETRIES. Guarded by batch.finished (real match end)
        -- so UIEnjoy HUD mid-fight never triggers it.
        elseif batch.finished and batch.end_screen(top) then
            retry(function()
                blog("end screen still up, re-confirm", { top = top, fight_st = fight })
                queue_keys(batch.vk_down, batch.vk_confirm)
            end)
        end
    end
end
batch.install_key_hooks = install_key_hooks
batch.speed_tick = speed_tick
batch.is_replay_flow = is_replay_flow
batch.keyboard_key_value = keyboard_key_value
batch.start_favorites_batch = start_favorites_batch
end -- batch block

-- ---------------------------------------------------------------------------
-- Config (remembered in fixed base folder; folder choices live inside it)
-- ---------------------------------------------------------------------------
local function config_path() return BASE_DIR .. "config.json" end
local function save_config()
    ensure_dir(BASE_DIR)
    pcall(json.dump_file, config_path(), {
        enabled = cfg.enabled, replay_dir = cfg.replay_dir, combo_dir = cfg.combo_dir,
        skip_intro = cfg.skip_intro, skip_end = cfg.skip_end, speed = cfg.speed, overwrite = cfg.overwrite,
        hitbox_raw_test = cfg.hitbox_raw_test,
        fav_keys = cfg.fav_keys,
    })
end
local function load_config()
    local data = safe(function() return json.load_file(config_path()) end)
    if type(data) ~= "table" then return end
    for _, k in ipairs({ "enabled", "skip_intro", "skip_end", "speed", "overwrite", "hitbox_raw_test" }) do
        if type(data[k]) == "boolean" then cfg[k] = data[k] end
    end
    if type(data.replay_dir) == "string" and data.replay_dir ~= "" then cfg.replay_dir = data.replay_dir end
    if type(data.combo_dir) == "string" and data.combo_dir ~= "" then cfg.combo_dir = data.combo_dir end
    -- migrate pre-split config: single output_dir base -> base/replays + base/combos
    if type(data.output_dir) == "string" and data.output_dir ~= "" then
        local base = norm_dir(data.output_dir, BASE_DIR)
        if type(data.replay_dir) ~= "string" then cfg.replay_dir = base .. "replays/" end
        if type(data.combo_dir) ~= "string" then cfg.combo_dir = base .. "combos/" end
    end
    if type(data.fav_keys) == "table" then
        for _, k in ipairs({ "down", "confirm", "speed", "pause", "up", "skip" }) do
            if type(data.fav_keys[k]) == "string" and data.fav_keys[k] ~= "" then cfg.fav_keys[k] = data.fav_keys[k] end
        end
    end
end
load_config()

-- ---------------------------------------------------------------------------
-- Manual replay speed/skip. Physical keys do NOT take over or stop
-- anything: manual Tab/W/Esc-pause/alt-tab help is allowed alongside the
-- automation. Only a rewind invalidates the capture (rewind_check).
-- ---------------------------------------------------------------------------
local manual = { intro_skipped = false, skip_fight = nil, skip_wait = 0,
    win_skip_state = nil, speed_presses = 0, end_pending = false, end_wait = 0, end_age = 0,
    end_confirm = false, end_tries = 0, end_retry_age = 0 }
local function manual_tick()
    if batch.active then return end
    -- Queued manual keys (above all the F of S,F End Replay) must keep this
    -- tick alive: end_pending is cleared when S,F are queued and capture has
    -- already ended, so without this the F stranded in the queue forever --
    -- cursor moved to End Replay, confirm never fired (in-game report).
    local queued = false
    for _, k in ipairs(batch.keys) do if k.manual or k.end_replay then queued = true break end end
    local owed = state.post_match_skip or manual.end_pending or manual.end_confirm or queued
    if not cfg.enabled and not owed then return end
    -- post_match_skip: capture already ended at fight_st 7, one Tab still owed;
    -- end_pending/end_confirm: Tab done, S/F End Replay selection still owed
    if not state.capturing and not owed then return end
    local fight = state.last_fight_st or 0
    local replay = state.in_replay or get_flowmap_id() == 10
    -- At fight_st 7 the replay flow/FlowMap/in_replay flag can already be
    -- gone (endReplay fires first); requiring them here silently cancelled
    -- the owed match-end Tab. Only fight_st leaving 7 cancels it.
    if fight == 0 then
        state.post_match_skip = false
        -- intro_skipped reset per replay in emote hook, not here:
        -- a transient fight_st 0 between rounds must not re-arm it
        if not (manual.end_pending or manual.end_confirm or queued) then return end
    end
    if not replay and not (state.post_match_skip and fight == 7)
        and not (manual.end_pending or manual.end_confirm or queued) then return end
    -- user pause menu open: hold automation, drop queued speed/skip keys
    -- so W/Tab are not pressed into the menu; resume when it closes
    if batch.top_flow_type and batch.top_flow_type() == batch.PAUSE_MENU
        and not (manual.end_pending or manual.end_confirm) then
        for i = #batch.keys, 1, -1 do
            if batch.keys[i].manual or batch.keys[i].in_replay then
                table.remove(batch.keys, i)
            end
        end
        return
    end
    -- reuse batch key queue/injection machinery; queued keys still get
    -- pressed below (second key of S,F must not strand in the queue)
    if batch.active_vk then
        batch.press_age = (batch.press_age or 0) + 1
        if batch.press_age <= 90 then return end
        batch.active_vk, batch.press_age = nil, 0 -- stuck press must not block win/match-end keys
    end
    local ok = pcall(batch.install_key_hooks)
    if not ok then return end
    batch.vk_speed = batch.vk_speed or batch.keyboard_key_value(cfg.fav_keys.speed)
    batch.vk_skip = batch.vk_skip or batch.keyboard_key_value(cfg.fav_keys.skip)
    batch.vk_down = batch.vk_down or batch.keyboard_key_value(cfg.fav_keys.down)
    batch.vk_confirm = batch.vk_confirm or batch.keyboard_key_value(cfg.fav_keys.confirm)
    -- one Tab per demo (see batch.exit_tick): 2/3 intro round 1 only,
    -- 5/6 round win pose (single press, no separate 6 press), 7 match
    -- win demo. Never at fight_st 4, so no fight frames are skipped.
    if fight ~= manual.skip_fight then
        manual.skip_fight, manual.skip_wait = fight, 0
        if fight ~= 4 then batch.speed_prev_fight = fight end
        if fight == 4 then
            -- intro Tab round 1 only (see batch.exit_tick); reset per
            -- replay in the emote hook / at fight_st 0
            manual.win_skip_state, manual.skip_stage_fight, batch.win_tab_pressed, manual.win_demo_hold_until = nil, nil, nil, nil -- see batch.exit_tick
        end
    end
    if #batch.keys == 0 then
        if manual.end_pending then
            -- match-end Tab done: when Play Again / End Replay (or UIEnjoy)
            -- appears, S then F selects End Replay, like batch/initial Lua
            manual.end_age = manual.end_age + 1
            if manual.end_age > 1800 then manual.end_pending = false -- ~30s, give up
            elseif batch.end_screen(batch.top_flow_type()) and batch.vk_down and batch.vk_confirm
                and not (fight >= 2 and fight <= 6) then
                manual.end_wait = manual.end_wait + 1
                if manual.end_wait >= 30 then -- let the menu settle, cursor on Play Again
                    manual.end_pending = false
                    manual.end_confirm, manual.end_tries, manual.end_retry_age = true, 0, 0
                    batch.keys[#batch.keys + 1] = { vk = batch.vk_down, wait = 0, manual = true, end_replay = true }
                    -- 45f gap: confirm during cursor-move animation is ignored
                    batch.keys[#batch.keys + 1] = { vk = batch.vk_confirm, wait = 45, manual = true, end_replay = true }
                end
            else manual.end_wait = 0 end
        elseif manual.end_confirm then
            -- S,F queued/pressed: if the result menu is still up ~2s after
            -- the queue drained, F did not register -- re-press F only
            -- (cursor already on End Replay; another S would wrap it back)
            manual.end_retry_age = manual.end_retry_age + 1
            local top = batch.top_flow_type()
            if top and not batch.end_screen(top) then
                manual.end_confirm = false -- left the menu: End Replay worked
            elseif manual.end_retry_age > 120 then
                if manual.end_tries < 3 and batch.vk_confirm then
                    manual.end_tries, manual.end_retry_age = manual.end_tries + 1, 0
                    batch.keys[#batch.keys + 1] = { vk = batch.vk_confirm, wait = 0, manual = true, end_replay = true }
                else manual.end_confirm = false end
            end
        elseif cfg.skip_intro and batch.vk_skip and not manual.intro_skipped and (fight == 2 or fight == 3) then
            manual.intro_skipped = true
            batch.keys[#batch.keys + 1] = { vk = batch.vk_skip, wait = 0, manual = true, skip_intro = true }
        elseif cfg.skip_end and batch.vk_skip and batch.win_skip_segment(fight)
            and manual.win_skip_state ~= batch.win_skip_segment(fight)
            and not (batch.win_skip_segment(fight) == 5 and batch.match_decided()) then
            if batch.win_skip_ready(manual, fight) then
                manual.win_skip_state = batch.win_skip_segment(fight)
                if fight == 5 or fight == 6 then
                    batch.win_tab_pressed, batch.win_tab_at = true, batch.updates
                end
                if fight == 7 then
                    state.post_match_skip = false
                    manual.end_pending, manual.end_wait, manual.end_age = true, 0, 0
                end
                batch.keys[#batch.keys + 1] = { vk = batch.vk_skip, wait = 0, manual = true,
                    skip_win = true, match_end = fight == 7 }
            end
        elseif cfg.speed and batch.vk_speed and fight == 4 then
            batch.speed_tick(fight)
        end
    end
    -- press queued manual/speed keys (batch_tick validates its own; here simple)
    local k = batch.keys[1]
    if k and (k.manual or k.in_replay) then
        if k.end_replay then
            local top = batch.top_flow_type()
            if fight >= 2 and fight <= 6 then
                batch.keys = {}; manual.end_confirm = false; return -- still playing (UIEnjoy HUD), drop S/F
            end
            if top and not batch.end_screen(top) then
                batch.keys = {}; manual.end_confirm = false; return -- menu gone, drop S/F
            elseif not top then
                -- transient no-flow frame after S: hold F, don't drop it
                k.age = (k.age or 0) + 1
                if k.age > 600 then batch.keys = {}; manual.end_confirm = false end
                return
            end
        end
        if k.wait and k.wait > 0 then k.wait = k.wait - 1; return end
        if k.in_replay and fight ~= 4 then
            table.remove(batch.keys, 1); return
        end
        if k.skip_intro and not (fight >= 2 and fight <= 4 and batch.is_replay_flow()) then
            table.remove(batch.keys, 1); return
        end
        if k.skip_win and not ((k.match_end and fight == 7)
            or (not k.match_end and fight >= 5 and fight <= 6 and batch.is_replay_flow())) then
            table.remove(batch.keys, 1); return
        end
        batch.active_vk, batch.press_step, batch.press_started, batch.press_age = k.vk, 0, os.time(), 0
        table.remove(batch.keys, 1)
    end
end

-- Auto-scan favorites: on entering the replay-list screen (flow change) and
-- when the panel tree is opened. Throttled (flow checked every 30 drawn
-- frames); retries a few times while the list loads. Manual Scan remains.
local auto_scan = { top = nil, tick = 0, attempts = 0, last = 0, force = false, panel_open = false }
local function auto_scan_tick()
    if batch.active or state.capturing then return end -- top-flow check below gates to the list screen
    auto_scan.tick = auto_scan.tick + 1
    if not auto_scan.force and auto_scan.tick % 30 ~= 0 then return end
    local top = batch.top_flow_type()
    if top ~= auto_scan.top then auto_scan.top, auto_scan.attempts, auto_scan.last = top, 0, 0 end
    local on_list = top and top:find("^app%.UICFNReplayTop") and top ~= batch.FLOW_LOCAL
    if not on_list then auto_scan.force = false; return end
    if not auto_scan.force and auto_scan.attempts >= 1 and #favorites.list > 0 then return end
    if auto_scan.attempts >= 5 and not auto_scan.force then return end
    if not auto_scan.force and os.time() - auto_scan.last < 3 then return end
    local was_force, was_scanned = auto_scan.force, favorites.scanned
    auto_scan.force, auto_scan.last = false, os.time()
    auto_scan.attempts = auto_scan.attempts + 1
    local ok, n, missing = pcall(scan_favorites)
    if ok and (was_force or not was_scanned) then -- don't overwrite batch-done status on return to list
        state.status = string.format("favorites: %d found, %d pending", n, missing)
    elseif not ok and auto_scan.attempts == 1 then
        state.status = "scan error (open Replay > Favorites): " .. tostring(n)
    end
end

-- ---------------------------------------------------------------------------
-- Hooks
-- ---------------------------------------------------------------------------
local function hook_status(name, ok) state.hooks[name] = ok and "ok" or "missing" end
pcall(function()
    local t = sdk.find_type_definition("app.esports.bBattleFighterEmoteFlow")
    local m = t and t:get_method("setup")
    hook_status("emote", m ~= nil)
    if m then sdk.hook(m, function(args)
        local obj = sdk.to_managed_object(args[2])
        if obj and obj.mInputType == 3 then
            state.in_replay = true
            manual.intro_skipped, manual.win_skip_state, manual.skip_fight = false, nil, nil
            batch.start_speed_pressed, batch.speed_start_wait = nil, nil
            batch.speed_presses, batch.speed_mult = 0, nil
            manual.end_pending, manual.end_confirm = false, false
            state.post_match_skip = false
            batch.speed_presses, batch.speed_w = 0, nil
        end
    end, function(r) return r end) end
    local tf = sdk.find_type_definition("app.battle.bBattleFlow")
    local me = tf and tf:get_method("endReplay")
    hook_status("endReplay", me ~= nil)
    if me then sdk.hook(me, function(args)
        -- keep post_match_skip: endReplay can fire before the owed
        -- match-end Tab; manual_tick cancels it when fight_st leaves 7
        state.in_replay = false
        if state.capturing and not state.training.active then end_session("endReplay") end
    end, function(r) return r end) end
end)
pcall(function()
    local td = sdk.find_type_definition("app.BattleReplayDataManager")
    local found = false
    for _, m in ipairs(td and td:get_methods() or {}) do
        local ptypes = safe(function() return m:get_param_types() end) or {}
        if safe(function() return m:get_name() end) == "AddReplayData" and #ptypes == 5 then
            found = true
            sdk.hook(m, function(args)
                pcall(function()
                    local brd = sdk.to_managed_object(args[3])
                    if not brd or select(2, type_name(brd)) ~= "app.BattleReplayData" then return end
                    local id = safe(function() return sdk.to_managed_object(args[4]):call("ToString") end)
                    if id == "" then id = nil end
                    local info = safe(function() return sdk.to_managed_object(args[5]) end)
                    local meta = info and read_replay_info(info) or nil
                    if meta and not id then id = meta.replay_id end
                    local a = safe(function() return brd:get_address() end)
                    if a then state.replay_meta[a] = { origin = id and "online" or "local",
                        replay_id = id, meta = meta } end
                    if id then state.last_online_id, state.online_seq = id, state.online_seq + 1 end
                end)
            end, function(r) return r end)
        end
    end
    hook_status("AddReplayData", found)
end)
pcall(function()
    local td = sdk.find_type_definition("app.BattleFlow")
    local m = td and td:get_method("UpdateFrameEnd()")
    hook_status("UpdateFrameEnd", m ~= nil)
    if m then sdk.hook(m, function(args)
        if not (replay_capture_enabled() or state.capturing) then return end
        local ok, err = pcall(on_frame)
        if not ok then state.error = tostring(err) end
    end, function(r) return r end) end
end)

re.on_frame(function()
    local ok, err = pcall(on_frame)
    if not ok then state.error = tostring(err) end
    ok, err = pcall(batch_tick)
    if not ok and batch.active then stop_batch("error: " .. tostring(err)) end
    pcall(manual_tick)
    pcall(auto_scan_tick)
end)
re.on_script_reset(function()
    if state.capturing then end_session("manual") end
end)

-- ---------------------------------------------------------------------------
-- Panel: Replay | Training (no Settings tab); folder field in each tab,
-- shared header = enable + status only
-- ---------------------------------------------------------------------------
local ui = { tab = "Replay", folder_text = {}, folder_tab = nil }
local function ui_call(name, ...) return pcall(imgui[name], ...) end
local function changed_checkbox(label, value)
    local ok, changed, new = pcall(imgui.checkbox, label, value)
    if ok and changed then return true, new end
    return false, value
end
local function fav_label(f)
    local sym = "○"
    if batch.active and batch.last_played == f.replay_id then sym = "◐"
    elseif f.saved then sym = "✓" end
    local p = f.meta and f.meta.players or {}
    local function side(x)
        if not x then return "?" end
        return (FIGHTER_NAMES[math.tointeger(tonumber(x.playing_character_id or x.character_id) or -1) or -1] or "?")
            .. " " .. tostring(x.nick or "")
    end
    return sym .. " " .. f.replay_id .. "  " .. side(p[1]) .. " vs " .. side(p[2])
end
local COL = { accent = 0xFF06B6F9, ok = 0xFF4ADE80, warn = 0xFFFACC15, err = 0xFF6666FF, dim = 0xFF9A9A9A }
local function text_colored(color, text)
    if imgui.text_colored then pcall(imgui.text_colored, text, color) else imgui.text(text) end
end
-- One path field per tab, showing the full resolved path. The edit buffer
-- holds exactly what the user typed (never reformatted mid-edit); each
-- change is parsed back to the stored form (relative under reframework/data
-- or absolute). Buffer resyncs to the resolved form on tab switch / Reset.
local function draw_folder_field(label, key, default)
    text_colored(COL.accent, label .. ":")
    if ui.folder_text[key] == nil or ui.folder_tab ~= ui.tab then
        ui.folder_text[key] = resolved_folder(cfg[key], default)
    end
    ui.folder_tab = ui.tab
    local function apply(value)
        if value == cfg[key] then return end
        cfg[key] = value
        if key == "replay_dir" then
            captured_cache, captured_cache_dir = nil, nil
            refresh_captured_cache() -- checkmarks from the new folder, now
            for _, f in ipairs(favorites.list) do f.saved = captured_path(f.replay_id) end
        end
        ui.cfg_dirty = true
    end
    local ok, ch, text = pcall(imgui.input_text, "##" .. key, ui.folder_text[key])
    if ok and ch and text ~= ui.folder_text[key] then
        ui.folder_text[key] = text
        apply(parse_folder_input(text, default))
    end
    imgui.same_line()
    if imgui.button("Reset##" .. key) then
        apply(default)
        ui.folder_text[key] = resolved_folder(default, default)
    end
    -- Throttled config save (was a JSON dump per keystroke); dirty flag
    -- flushes on a later draw so the final keystroke is not lost.
    local now = os.time()
    if ui.cfg_dirty and now ~= ui.cfg_saved_at then
        ui.cfg_saved_at, ui.cfg_dirty = now, false
        save_config()
    end
end
local function draw_replay_tab()
    local changed, v
    changed, v = changed_checkbox("Max speed", cfg.speed)
    if changed then cfg.speed = v; save_config() end
    imgui.same_line()
    changed, v = changed_checkbox("Skip demo", cfg.skip_intro)
    if changed then cfg.skip_intro = v; save_config() end
    imgui.same_line()
    changed, v = changed_checkbox("Skip end demo", cfg.skip_end)
    if changed then cfg.skip_end = v; save_config() end
    imgui.same_line()
    changed, v = changed_checkbox("Overwrite captured", cfg.overwrite)
    if changed then cfg.overwrite = v; save_config() end
    if cfg.overwrite then
        text_colored(COL.warn, "Recapture overwrites the file: comments/favorite/review/video in it are lost.")
    end
    if imgui.button("Scan favorites") then
        local ok, n, missing = pcall(scan_favorites)
        if ok then auto_scan.attempts, auto_scan.last = math.max(auto_scan.attempts, 1), os.time() end
        state.status = ok and string.format("favorites: %d found, %d pending", n, missing)
            or ("scan error (open Replay > Favorites): " .. tostring(n))
    end
    imgui.same_line()
    if batch.active then
        if imgui.button("Stop batch") then stop_batch("stopped by user") end
    elseif imgui.button(cfg.overwrite and "Capture all (overwrite)" or "Capture all pending") then
        local ok, err = pcall(batch.start_favorites_batch, nil)
        if not ok then state.status = tostring(err) end
    end
    draw_folder_field("Replay folder", "replay_dir", DEFAULT_REPLAY_DIR)
    imgui.separator()
    if not favorites.scanned then imgui.text("Open Replay > Favorites (auto-scans).") end
    for _, f in ipairs(favorites.list) do
        local done = f.saved
        text_colored(done and COL.ok or COL.warn, fav_label(f))
        imgui.same_line()
        if not batch.active and imgui.button((done and "Recapture##" or "Capture##") .. f.replay_id) then
            local ok, err = pcall(batch.start_favorites_batch, f.replay_id)
            if not ok then state.status = tostring(err) end
        end
    end
end
local function draw_training_tab()
    draw_folder_field("Combo folder", "combo_dir", DEFAULT_COMBO_DIR)
    imgui.text("Manual session. Start in training, record combos, stop to save.")
    imgui.text("Combos this session: " .. tostring(state.training.combos))
    if state.training.active then
        if imgui.button("Stop & save") then
            if state.training.current and state.session then
                state.training.current.last = #state.session.frames
                state.training.segments[#state.training.segments + 1] = state.training.current
                state.training.current = nil
            end
            end_session("manual")
        end
    elseif imgui.button("Start session") then
        if state.in_replay or get_flowmap_id() == 10 then
            state.status = "training: leave replay first"
        else
            state.training.active, state.training.segments, state.training.combos = true, {}, 0
            state.capture_skipped = false
            start_session(false, true)
            if state.session then state.session.kind = "training" end
            state.status = "training: recording (manual stop saves combos file)"
        end
    end
end
local function draw_footer()
    imgui.text("Hooks: emote=" .. tostring(state.hooks.emote)
        .. " endReplay=" .. tostring(state.hooks.endReplay)
        .. " AddReplayData=" .. tostring(state.hooks.AddReplayData)
        .. " UpdateFrameEnd=" .. tostring(state.hooks.UpdateFrameEnd))
end
re.on_draw_ui(function()
    if imgui.tree_node("Lab Monster Capture") then
        if not auto_scan.panel_open then
            auto_scan.panel_open = true
            -- Restore captured checkmarks from existing replay_*.json on
            -- every panel open (game restart / UI close-reopen): one glob
            -- set here, never per drawn frame.
            refresh_captured_cache()
            for _, f in ipairs(favorites.list) do
                f.saved = captured_path(f.replay_id) or f.saved
            end
            if not favorites.scanned or os.time() - auto_scan.last > 10 then
                auto_scan.force = true -- scanned next on_frame, not in draw
            end
        end
        local changed, v = changed_checkbox("Capture manual replays", cfg.enabled)
        if changed then cfg.enabled = v; save_config() end
        imgui.same_line()
        text_colored(state.capturing and COL.warn or COL.dim,
            state.capturing and "◐ capturing" or "○ idle")
        imgui.separator()
        for _, tab in ipairs({ "Replay", "Training" }) do
            local active = ui.tab == tab
            if active and imgui.push_style_color then
                pcall(imgui.push_style_color, 21, COL.accent) -- ImGuiCol_Button
                pcall(imgui.push_style_color, 22, COL.accent) -- ButtonHovered
            end
            local label = tab == "Training" and "Training (testing)" or tab
            if imgui.button((active and "[ " or "") .. label .. (active and " ]" or "")) then ui.tab = tab end
            if active and imgui.pop_style_color then pcall(imgui.pop_style_color, 2) end
            imgui.same_line()
        end
        imgui.new_line()
        imgui.separator()
        local ok, err = pcall(function()
            if ui.tab == "Replay" then draw_replay_tab() else draw_training_tab() end
        end)
        if not ok then state.error = tostring(err) end
        imgui.separator()
        text_colored(COL.accent, "Status: " .. (state.status or ""))
        if state.error then text_colored(COL.err, "✕ ERROR: " .. state.error) end
        for _, f in ipairs(state.files) do text_colored(COL.ok, "✓ " .. basename(f)) end
        imgui.separator()
        draw_footer()
        imgui.tree_pop()
    else
        auto_scan.panel_open = false
    end
end)
