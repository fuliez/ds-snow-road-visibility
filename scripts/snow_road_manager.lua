-- ============================================================================
-- SnowRoadManager: 冬季积雪期人工铺设加速道路（卵石路窄径 & 哈姆雷特石板路）视口滑窗渲染器
-- 适用于《饥荒：单机版》（本体 / 巨人国 / 海难 / 哈姆雷特，API Version 6）
--
-- 核心设计：
-- 1. 三档原生积雪过渡图集（snow_road_clear / snow_road_natural / snow_road_light）：
--    - 严格保留卵石路（GROUND.ROAD）47 态 Marching-Squares 蜿蜒窄小路形态；
--    - 基于原版 snow.tex 无缝雪团遮罩与边缘向内距离场烘焙积雪渐变镂空：透明/半透明处
--      直接透出底下 MapComponent 渲染的真实动态雪地（自动随昼夜黄昏火光同步变色！），
--      彻底摒弃在单机版 BACKGROUND 层无效的 SetAddColour 以及压暗路面的 RGB<1 乘色；
--    - 精确采用 600px (4.0000x4.0000 世界单位，IEEE-754 零浮点缝隙) 网格避免半透明重叠接缝。
-- 2. 同步支持跨世界带入雪地铺设的哈姆雷特石板路地皮（GROUND.COBBLEROAD），
--    还原编织石砖街面、凸起路牙悬挑（SortOrder = 2）及对应档位的覆雪斑驳效果。
-- 3. 性能与存档安全：
--    - 非雪天、春季泥泞（mud.tex）、洞穴、火山、哈姆雷特室内零定时器零实体（0.000ms）；
--    - 积雪期采用相机视窗 + 实体对象池复用（persists = false，零存档写入）；
--    - 草叉铺挖经 Map:SetTile 钩子同帧局部刷新 3x3 邻域。
-- ============================================================================

local SnowRoadManager = {}

local FLOOR = math.floor
local MIN = math.min
local MAX = math.max
local ABS = math.abs

-- 256 -> 48 态 Klei 标准 Marching-Squares 悬挑元素映射表（索引 = 8邻域掩码 + 1）
local MASK_TO_ELEM = {
    17, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
    18, 2, 3, 4, 42, 6, 7, 8, 35, 10, 11, 12, 48, 14, 15, 16,
    19, 36, 3, 4, 5, 6, 7, 8, 43, 47, 11, 12, 13, 14, 15, 16,
    20, 36, 3, 4, 42, 6, 7, 8, 39, 47, 11, 12, 48, 14, 15, 16,
    21, 44, 33, 45, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16,
    22, 44, 33, 45, 42, 6, 7, 8, 35, 10, 11, 12, 48, 14, 15, 16,
    23, 40, 33, 45, 5, 6, 7, 8, 43, 47, 11, 12, 13, 14, 15, 16,
    24, 40, 33, 45, 42, 6, 7, 8, 39, 47, 11, 12, 48, 14, 15, 16,
    25, 2, 41, 4, 34, 6, 46, 8, 9, 10, 11, 12, 13, 14, 15, 16,
    26, 2, 41, 4, 38, 6, 46, 8, 35, 10, 11, 12, 48, 14, 15, 16,
    27, 36, 41, 4, 34, 6, 46, 8, 43, 47, 11, 12, 13, 14, 15, 16,
    28, 36, 41, 4, 38, 6, 46, 8, 39, 47, 11, 12, 48, 14, 15, 16,
    29, 44, 37, 45, 34, 6, 46, 8, 9, 10, 11, 12, 13, 14, 15, 16,
    30, 44, 37, 45, 38, 6, 46, 8, 35, 10, 11, 12, 48, 14, 15, 16,
    31, 40, 37, 45, 34, 6, 46, 8, 43, 47, 11, 12, 13, 14, 15, 16,
    32, 40, 37, 45, 38, 6, 46, 8, 39, 47, 11, 12, 48, 14, 15, 16,
}

local COBBLE_ANIM_NAMES = {}
local STONEROAD_ANIM_NAMES = {}
for i = 1, 48 do
    local suffix = (i < 10) and ("0" .. tostring(i)) or tostring(i)
    COBBLE_ANIM_NAMES[i] = "c" .. suffix
    STONEROAD_ANIM_NAMES[i] = "s" .. suffix
end

local SNOW_ON_THRESHOLD = 0.035
local SNOW_OFF_THRESHOLD = 0.020
local SNOW_FULL_FADE_SPAN = 0.160
local POLL_INTERVAL = 0.15

local function BuildTilePriorityTable()
    local prio = {}
    local ok, groundtiles = pcall(require, "worldtiledefs")
    if ok and type(groundtiles) == "table" and type(groundtiles.ground) == "table" then
        for idx, entry in ipairs(groundtiles.ground) do
            local tile_id = entry and entry[1]
            if type(tile_id) == "number" and prio[tile_id] == nil then
                prio[tile_id] = idx
            end
        end
    end
    return prio
end

local function CalibrateGrid(map)
    local cx, _, cz = map:GetTileCenterPoint(0, 0, 0)
    local tx0, ty0 = map:GetTileCoordsAtPoint(cx, 0, cz)
    local tx_e, _ = map:GetTileCoordsAtPoint(cx + 4.0, 0, cz)
    local _, ty_s = map:GetTileCoordsAtPoint(cx, 0, cz + 4.0)
    local step_x = (tx_e >= tx0) and 1 or -1
    local step_y = (ty_s >= ty0) and 1 or -1
    local mw, mh = map:GetSize()
    return {
        cx = cx,
        cz = cz,
        tx0 = tx0,
        ty0 = ty0,
        step_x = step_x,
        step_y = step_y,
        width = mw or 0,
        height = mh or 0,
    }
end

local function CreateOverlayEntity(build_name)
    local inst = CreateEntity()
    inst.persists = false
    inst.entity:AddTransform()
    inst.entity:AddAnimState()
    inst.entity:SetCanSleep(false)

    inst:AddTag("FX")
    inst:AddTag("NOCLICK")
    inst:AddTag("NOBLOCK")

    inst.AnimState:SetBank(build_name)
    inst.AnimState:SetBuild(build_name)
    inst.AnimState:SetOrientation(ANIM_ORIENTATION.OnGround)
    inst.AnimState:SetLayer(LAYER_BACKGROUND)
    inst.AnimState:SetSortOrder(1)
    inst.AnimState:PlayAnimation("c01", false)

    return inst
end

function SnowRoadManager.Install(config)
    local enable_road = config.enable_turf_road ~= false
    local enable_cobbleroad = config.enable_turf_cobbleroad ~= false
    if not enable_road and not enable_cobbleroad then
        return
    end

    local style = config.snow_style or "natural"
    if style ~= "clear" and style ~= "natural" and style ~= "light" then
        style = "natural"
    end
    local build_name = "snow_road_" .. style

    local base_radius = tonumber(config.view_radius_tiles) or 10
    if base_radius < 6 then
        base_radius = 6
    elseif base_radius > 18 then
        base_radius = 18
    end

    local state = {
        world = nil,
        map = nil,
        grid = nil,
        tile_prio = nil,
        prio_road = 1,
        prio_cobbleroad = 39,
        tile_road = GROUND.ROAD,
        tile_cobbleroad = GROUND.COBBLEROAD,
        tile_interior = GROUND.INTERIOR,
        tile_flood = GROUND.FLOOD,
        overlay_is_snow = true,
        active = false,
        last_fade_alpha = -1,
        center_tx = nil,
        center_ty = nil,
        eff_radius = base_radius,
        active_base = {},
        active_curb = {},
        free_pool = {},
        poll_task = nil,
    }

    local StopPolling

    local function AcquireEntity(sort_order, fade_alpha)
        local n = #state.free_pool
        local ent
        if n > 0 then
            ent = state.free_pool[n]
            state.free_pool[n] = nil
            if ent and ent:IsValid() then
                ent:ReturnToScene()
            else
                ent = CreateOverlayEntity(build_name)
            end
        else
            ent = CreateOverlayEntity(build_name)
        end
        if ent._srv_sort ~= sort_order then
            ent.AnimState:SetSortOrder(sort_order)
            ent._srv_sort = sort_order
        end
        if ent._srv_fade ~= fade_alpha then
            -- 严格保持 RGB = 1.0 原色不压暗路面，仅用 alpha 控制初雪/融雪渐入渐出
            ent.AnimState:SetMultColour(1.0, 1.0, 1.0, fade_alpha)
            ent._srv_fade = fade_alpha
        end
        return ent
    end

    local function ReleaseEntity(ent)
        if ent and ent:IsValid() then
            ent:RemoveFromScene()
            state.free_pool[#state.free_pool + 1] = ent
        end
    end

    local function ReleaseAllActive()
        for k, ent in pairs(state.active_base) do
            ReleaseEntity(ent)
            state.active_base[k] = nil
        end
        for k, ent in pairs(state.active_curb) do
            ReleaseEntity(ent)
            state.active_curb[k] = nil
        end
        state.center_tx = nil
        state.center_ty = nil
        state.active = false
        if StopPolling then
            StopPolling()
        end
    end

    StopPolling = function()
        if state.poll_task ~= nil then
            state.poll_task:Cancel()
            state.poll_task = nil
        end
    end

    local function ApplyFadeToAll(fade_alpha)
        if ABS(fade_alpha - state.last_fade_alpha) < 0.005 then
            return
        end
        state.last_fade_alpha = fade_alpha
        for _, ent in pairs(state.active_base) do
            if ent and ent:IsValid() then
                ent.AnimState:SetMultColour(1.0, 1.0, 1.0, fade_alpha)
                ent._srv_fade = fade_alpha
            end
        end
        for _, ent in pairs(state.active_curb) do
            if ent and ent:IsValid() then
                ent.AnimState:SetMultColour(1.0, 1.0, 1.0, fade_alpha)
                ent._srv_fade = fade_alpha
            end
        end
    end

    local function GetSafeTile(map, grid, tx, ty)
        if tx < 0 or ty < 0 or tx >= grid.width or ty >= grid.height then
            return GROUND.IMPASSABLE
        end
        return map:GetTile(tx, ty) or GROUND.IMPASSABLE
    end

    local function IsEncroachingOnRoad(nt)
        if nt == nil or nt == state.tile_road then
            return false
        end
        if enable_cobbleroad and state.tile_cobbleroad ~= nil and nt == state.tile_cobbleroad then
            return false
        end
        if state.tile_flood ~= nil and nt == state.tile_flood then
            return false
        end
        if nt >= GROUND.UNDERGROUND then
            return false
        end
        local p = state.tile_prio[nt]
        return p ~= nil and p > state.prio_road
    end

    local function CanReceiveCobbleroadCurb(nt)
        if nt == nil or nt == GROUND.IMPASSABLE or nt == GROUND.INVALID then
            return false
        end
        if nt == state.tile_cobbleroad or nt >= GROUND.UNDERGROUND then
            return false
        end
        if state.tile_interior ~= nil and nt == state.tile_interior then
            return false
        end
        local p = state.tile_prio[nt]
        if p == nil then
            return false
        end
        return p < state.prio_cobbleroad
    end

    local function UpdateSingleTile(tx, ty)
        local map = state.map
        local grid = state.grid
        if not map or not grid then
            return
        end
        if tx < 0 or ty < 0 or tx >= grid.width or ty >= grid.height then
            return
        end

        local key = ty * 65536 + tx
        local t = map:GetTile(tx, ty)
        local sx = grid.step_x
        local sy = grid.step_y
        local wx = grid.cx + (tx - grid.tx0) * sx * 4.0
        local wz = grid.cz + (ty - grid.ty0) * sy * 4.0
        local fade_alpha = (state.last_fade_alpha >= 0) and state.last_fade_alpha or 1.0

        local want_base_anim = nil
        if enable_road and t == state.tile_road then
            local mask = 0
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx - sx, ty)) then mask = mask + 1 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx, ty - sy)) then mask = mask + 2 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx + sx, ty)) then mask = mask + 4 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx, ty + sy)) then mask = mask + 8 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx - sx, ty - sy)) then mask = mask + 16 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx + sx, ty - sy)) then mask = mask + 32 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx + sx, ty + sy)) then mask = mask + 64 end
            if IsEncroachingOnRoad(GetSafeTile(map, grid, tx - sx, ty + sy)) then mask = mask + 128 end

            local elem = (mask == 0) and 1 or MASK_TO_ELEM[mask + 1]
            want_base_anim = COBBLE_ANIM_NAMES[elem]
        elseif enable_cobbleroad and state.tile_cobbleroad ~= nil and t == state.tile_cobbleroad then
            want_base_anim = STONEROAD_ANIM_NAMES[1]
        end

        local cur_base = state.active_base[key]
        if want_base_anim ~= nil then
            if cur_base == nil or not cur_base:IsValid() then
                cur_base = AcquireEntity(1, fade_alpha)
                state.active_base[key] = cur_base
            end
            if cur_base._srv_tx ~= tx or cur_base._srv_ty ~= ty then
                cur_base.Transform:SetPosition(wx, 0, wz)
                cur_base._srv_tx = tx
                cur_base._srv_ty = ty
            end
            if cur_base._srv_anim ~= want_base_anim then
                cur_base.AnimState:PlayAnimation(want_base_anim, false)
                cur_base._srv_anim = want_base_anim
            end
        elseif cur_base ~= nil then
            ReleaseEntity(cur_base)
            state.active_base[key] = nil
        end

        local want_curb_anim = nil
        if enable_cobbleroad and state.tile_cobbleroad ~= nil and CanReceiveCobbleroadCurb(t) then
            local tc = state.tile_cobbleroad
            local cmask = 0
            if GetSafeTile(map, grid, tx - sx, ty) == tc then cmask = cmask + 1 end
            if GetSafeTile(map, grid, tx, ty - sy) == tc then cmask = cmask + 2 end
            if GetSafeTile(map, grid, tx + sx, ty) == tc then cmask = cmask + 4 end
            if GetSafeTile(map, grid, tx, ty + sy) == tc then cmask = cmask + 8 end
            if GetSafeTile(map, grid, tx - sx, ty - sy) == tc then cmask = cmask + 16 end
            if GetSafeTile(map, grid, tx + sx, ty - sy) == tc then cmask = cmask + 32 end
            if GetSafeTile(map, grid, tx + sx, ty + sy) == tc then cmask = cmask + 64 end
            if GetSafeTile(map, grid, tx - sx, ty + sy) == tc then cmask = cmask + 128 end

            if cmask ~= 0 then
                local celem = MASK_TO_ELEM[cmask + 1]
                if celem ~= 17 then
                    want_curb_anim = STONEROAD_ANIM_NAMES[celem]
                end
            end
        end

        local cur_curb = state.active_curb[key]
        if want_curb_anim ~= nil then
            if cur_curb == nil or not cur_curb:IsValid() then
                cur_curb = AcquireEntity(2, fade_alpha)
                state.active_curb[key] = cur_curb
            end
            if cur_curb._srv_tx ~= tx or cur_curb._srv_ty ~= ty then
                cur_curb.Transform:SetPosition(wx, 0, wz)
                cur_curb._srv_tx = tx
                cur_curb._srv_ty = ty
            end
            if cur_curb._srv_anim ~= want_curb_anim then
                cur_curb.AnimState:PlayAnimation(want_curb_anim, false)
                cur_curb._srv_anim = want_curb_anim
            end
        elseif cur_curb ~= nil then
            ReleaseEntity(cur_curb)
            state.active_curb[key] = nil
        end
    end

    local function RefreshWindow(new_tx, new_ty, new_r, force_full)
        local old_tx = state.center_tx
        local old_ty = state.center_ty
        local old_r = state.eff_radius

        state.center_tx = new_tx
        state.center_ty = new_ty
        state.eff_radius = new_r

        local min_tx = new_tx - new_r
        local max_tx = new_tx + new_r
        local min_ty = new_ty - new_r
        local max_ty = new_ty + new_r

        for k, ent in pairs(state.active_base) do
            local ty = FLOOR(k / 65536)
            local tx = k - ty * 65536
            if tx < min_tx or tx > max_tx or ty < min_ty or ty > max_ty then
                ReleaseEntity(ent)
                state.active_base[k] = nil
            end
        end
        for k, ent in pairs(state.active_curb) do
            local ty = FLOOR(k / 65536)
            local tx = k - ty * 65536
            if tx < min_tx or tx > max_tx or ty < min_ty or ty > max_ty then
                ReleaseEntity(ent)
                state.active_curb[k] = nil
            end
        end

        if force_full or old_tx == nil or old_ty == nil
            or ABS(new_tx - old_tx) > 3 or ABS(new_ty - old_ty) > 3 or new_r ~= old_r then
            for ty = min_ty, max_ty do
                for tx = min_tx, max_tx do
                    UpdateSingleTile(tx, ty)
                end
            end
        else
            local old_min_tx = old_tx - old_r
            local old_max_tx = old_tx + old_r
            local old_min_ty = old_ty - old_r
            local old_max_ty = old_ty + old_r
            for ty = min_ty, max_ty do
                for tx = min_tx, max_tx do
                    if tx < old_min_tx or tx > old_max_tx or ty < old_min_ty or ty > old_max_ty then
                        UpdateSingleTile(tx, ty)
                    end
                end
            end
        end
    end

    local function EvaluateAndUpdate(force_full)
        local world = state.world
        if not world or not world:IsValid() or not state.map then
            return
        end

        if (world.IsCave and world:IsCave()) or world:HasTag("cave") or world:HasTag("volcano") then
            if state.active then
                ReleaseAllActive()
            end
            return
        end

        local cam = rawget(_G, "TheCamera")
        if (cam and cam.interior) or (world.components.interiorspawner and world.components.interiorspawner:IsInInterior()) then
            if state.active then
                ReleaseAllActive()
            end
            return
        end

        local sm = GetSeasonManager()
        if not sm or not state.overlay_is_snow then
            if state.active then
                ReleaseAllActive()
            end
            return
        end

        if sm.IsSpring and sm:IsSpring() then
            if state.active then
                ReleaseAllActive()
            end
            return
        end

        local snow_pct = (sm.GetSnowPercent and sm:GetSnowPercent()) or sm.ground_snow_level or 0
        local thresh = state.active and SNOW_OFF_THRESHOLD or SNOW_ON_THRESHOLD
        if snow_pct < thresh then
            if state.active then
                ReleaseAllActive()
            end
            return
        end

        if state.grid == nil then
            state.grid = CalibrateGrid(state.map)
        end

        local ref_x, ref_y, ref_z = 0, 0, 0
        local player = GetPlayer()
        if cam and cam.currentpos then
            ref_x, ref_z = cam.currentpos.x, cam.currentpos.z
        elseif player and player:IsValid() then
            ref_x, ref_y, ref_z = player.Transform:GetWorldPosition()
        else
            return
        end

        local eff_r = base_radius
        if cam and type(cam.distance) == "number" and cam.distance > 34 then
            local extra = FLOOR((cam.distance - 30) / 5)
            eff_r = MIN(18, MAX(base_radius, base_radius + extra))
        end

        local fade_alpha = MIN(1.0, MAX(0.08, (snow_pct - SNOW_OFF_THRESHOLD) / SNOW_FULL_FADE_SPAN))

        local was_active = state.active
        state.active = true
        if state.poll_task == nil then
            state.poll_task = world:DoPeriodicTask(POLL_INTERVAL, function()
                EvaluateAndUpdate(false)
            end)
        end
        ApplyFadeToAll(fade_alpha)

        local tx, ty = state.map:GetTileCoordsAtPoint(ref_x, 0, ref_z)
        if tx == nil or ty == nil then
            return
        end

        if force_full or not was_active or tx ~= state.center_tx or ty ~= state.center_ty or eff_r ~= state.eff_radius then
            RefreshWindow(tx, ty, eff_r, force_full or not was_active)
        end
    end

    local function HookMapMethods(map)
        local mt = getmetatable(map)
        local idx = mt and mt.__index
        if type(idx) ~= "table" then
            return
        end

        if not rawget(idx, "_srv_map_hooked") then
            rawset(idx, "_srv_map_hooked", true)

            local old_set_overlay_tex = idx.SetOverlayTexture
            if type(old_set_overlay_tex) == "function" then
                idx.SetOverlayTexture = function(mself, tex_name, ...)
                    if state.map == mself and type(tex_name) == "string" then
                        local is_snow = string.find(tex_name, "snow", 1, true) ~= nil
                        if state.overlay_is_snow ~= is_snow then
                            state.overlay_is_snow = is_snow
                            if not is_snow and state.active then
                                ReleaseAllActive()
                            end
                        end
                    end
                    return old_set_overlay_tex(mself, tex_name, ...)
                end
            end

            local old_set_tile = idx.SetTile
            if type(old_set_tile) == "function" then
                idx.SetTile = function(mself, tx, ty, tile, ...)
                    local ret = old_set_tile(mself, tx, ty, tile, ...)
                    if state.active and state.map == mself and type(tx) == "number" and type(ty) == "number" then
                        local min_tx = (state.center_tx or tx) - state.eff_radius
                        local max_tx = (state.center_tx or tx) + state.eff_radius
                        local min_ty = (state.center_ty or ty) - state.eff_radius
                        local max_ty = (state.center_ty or ty) + state.eff_radius
                        for dy = -1, 1 do
                            local ny = ty + dy
                            if ny >= min_ty and ny <= max_ty then
                                for dx = -1, 1 do
                                    local nx = tx + dx
                                    if nx >= min_tx and nx <= max_tx then
                                        UpdateSingleTile(nx, ny)
                                    end
                                end
                            end
                        end
                    end
                    return ret
                end
            end
        end
    end

    SnowRoadManager.OnWorldCreated = function(world)
        StopPolling()
        ReleaseAllActive()
        state.free_pool = {}
        state.world = world
        state.map = world and world.Map or nil
        state.grid = nil
        state.overlay_is_snow = true
        state.last_fade_alpha = -1
        state.tile_prio = BuildTilePriorityTable()
        state.prio_road = state.tile_prio[GROUND.ROAD] or 1
        state.tile_cobbleroad = GROUND.COBBLEROAD
        state.tile_interior = GROUND.INTERIOR
        state.tile_flood = GROUND.FLOOD
        if state.tile_cobbleroad ~= nil then
            state.prio_cobbleroad = state.tile_prio[state.tile_cobbleroad] or 39
        end

        if state.map then
            HookMapMethods(state.map)
        end
    end

    SnowRoadManager.OnSimReady = function()
        local world = GetWorld()
        if not world or not world:IsValid() then
            return
        end
        if state.world ~= world then
            SnowRoadManager.OnWorldCreated(world)
        end

        world:ListenForEvent("snowstart", function()
            EvaluateAndUpdate(false)
        end)
        world:ListenForEvent("snowcoverchange", function()
            EvaluateAndUpdate(false)
        end)
        world:ListenForEvent("seasonChange", function(_, data)
            if data and data.season == "spring" then
                state.overlay_is_snow = false
                if state.active then
                    ReleaseAllActive()
                end
            elseif data and data.season == "winter" then
                state.overlay_is_snow = true
                EvaluateAndUpdate(true)
            else
                EvaluateAndUpdate(false)
            end
        end)

        EvaluateAndUpdate(true)
    end
end

return SnowRoadManager
