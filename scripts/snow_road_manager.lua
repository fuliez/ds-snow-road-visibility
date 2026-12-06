-- ============================================================================
-- SnowRoadManager: 冬季积雪期人工铺设加速道路（卵石路窄径 & 哈姆雷特石板路）视口滑窗渲染器
-- 适用于《饥荒：单机版》（本体 / 巨人国 / 海难 / 哈姆雷特，API Version 6）
--
-- 核心设计：
-- 1. 严格保持原版卵石路（GROUND.ROAD）被相邻高优先级地皮（草地/森林/草原/泥土等）
--    从两侧向内悬挑遮盖后的「蜿蜒窄小路」几何形态（47 态 Marching-Squares 内切图集），
--    绝不将整块 4x4 卵石路地皮画满方砖；多格铺设成广场时内部自动无缝连通。
-- 2. 同步支持跨世界带入雪地铺设的哈姆雷特石板路地皮（GROUND.COBBLEROAD），
--    还原其原版编织石砖街面与凸起路沿砖悬挑（SortOrder = 2）视觉效果。
-- 3. 性能与存档安全：
--    - 非雪天、春季泥泞（mud.tex）、洞穴、火山、哈姆雷特室内 100% 休眠（0.000ms 开销）；
--    - 积雪期采用相机目标滑窗 + 实体对象池复用（persists = false，零存档写入）；
--    - 玩家站立不动时不重复扫描地皮网格；草叉挖铺通过 Map:SetTile 钩子同帧局部刷新。
-- ============================================================================

local SnowRoadManager = {}

local FLOOR = math.floor
local MIN = math.min
local MAX = math.max
local ABS = math.abs

-- 256 -> 48 态 Klei 标准 Marching-Squares 悬挑元素映射表（索引 = 8邻域掩码 + 1）
-- 位定义：W=1(-X), N=2(-Z), E=4(+X), S=8(+Z), NW=16, NE=32, SE=64, SW=128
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

-- 预生成动画名称查表，避免运行期字符串拼接产生 GC
local COBBLE_ANIM_NAMES = {}
local STONEROAD_ANIM_NAMES = {}
for i = 1, 48 do
    local suffix = (i < 10) and ("0" .. tostring(i)) or tostring(i)
    COBBLE_ANIM_NAMES[i] = "c" .. suffix
    STONEROAD_ANIM_NAMES[i] = "s" .. suffix
end

-- 不同显示风格在满雪时的目标保留薄霜比例（通过 AnimState SetMultColour/SetAddColour 预乘无接缝控制）
local STYLE_FROST_TARGET = {
    clear = 0.00,
    natural = 0.14,
    light = 0.34,
}

-- 积雪激活与退出滞回阈值，避免临界点频繁抖动开关
local SNOW_ON_THRESHOLD = 0.04
local SNOW_OFF_THRESHOLD = 0.025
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

local function CreateOverlayEntity()
    local inst = CreateEntity()
    inst.persists = false
    inst.entity:AddTransform()
    inst.entity:AddAnimState()
    inst.entity:SetCanSleep(false)

    inst:AddTag("FX")
    inst:AddTag("NOCLICK")
    inst:AddTag("NOBLOCK")

    inst.AnimState:SetBank("snow_road_tiles")
    inst.AnimState:SetBuild("snow_road_tiles")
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

    local frost_target = STYLE_FROST_TARGET[config.snow_style or "natural"] or STYLE_FROST_TARGET.natural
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
        overlay_is_snow = true, -- forest/porkland/shipwrecked 默认初始化为 snow.tex
        active = false,
        last_frost = -1,
        center_tx = nil,
        center_ty = nil,
        eff_radius = base_radius,
        active_base = {}, -- key -> pooled entity (SortOrder = 1)
        active_curb = {}, -- key -> pooled entity (SortOrder = 2, 石板路外沿路牙)
        free_pool = {},
        poll_task = nil,
    }

    local StopPolling

    local function AcquireEntity(sort_order, frost)
        local n = #state.free_pool
        local ent
        if n > 0 then
            ent = state.free_pool[n]
            state.free_pool[n] = nil
            if ent and ent:IsValid() then
                ent:ReturnToScene()
            else
                ent = CreateOverlayEntity()
            end
        else
            ent = CreateOverlayEntity()
        end
        if ent._srv_sort ~= sort_order then
            ent.AnimState:SetSortOrder(sort_order)
            ent._srv_sort = sort_order
        end
        if ent._srv_frost ~= frost then
            local m = 1.0 - frost
            ent.AnimState:SetMultColour(m, m, m, 1.0)
            ent.AnimState:SetAddColour(frost, frost, frost, 1.0)
            ent._srv_frost = frost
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

    local function ApplyFrostToAll(frost)
        if ABS(frost - state.last_frost) < 0.004 then
            return
        end
        state.last_frost = frost
        local m = 1.0 - frost
        for _, ent in pairs(state.active_base) do
            if ent and ent:IsValid() then
                ent.AnimState:SetMultColour(m, m, m, 1.0)
                ent.AnimState:SetAddColour(frost, frost, frost, 1.0)
                ent._srv_frost = frost
            end
        end
        for _, ent in pairs(state.active_curb) do
            if ent and ent:IsValid() then
                ent.AnimState:SetMultColour(m, m, m, 1.0)
                ent.AnimState:SetAddColour(frost, frost, frost, 1.0)
                ent._srv_frost = frost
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
        -- 相邻为哈姆雷特石板路时，让卵石路直连石板路边缘，由石板路 SortOrder=2 路牙自然压边不留白缝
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
        -- 排除水面图层（SW/Hamlet 海洋图层排在列表末尾，优先级 > prio_cobbleroad，自然被 p < prio_cobbleroad 过滤）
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
        local frost = (state.last_frost >= 0) and state.last_frost or 0.0

        -- 1. 主路面层（SortOrder = 1）：GROUND.ROAD 窄路内切 或 GROUND.COBBLEROAD 石砖内芯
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
                cur_base = AcquireEntity(1, frost)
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

        -- 2. 石板路凸起路牙外悬挑层（SortOrder = 2）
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
                cur_curb = AcquireEntity(2, frost)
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

        -- 回收滑出视窗外的实体至对象池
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

        -- 增量扫描新进入视窗的边缘条带（若跨度较大或首次激活则全窗口扫描）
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

        -- 双重防护：巨人国/哈姆雷特春季使用 mud.tex，即便残雪数值尚未归零也不应覆盖春季泥浆图层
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

        local ref_x, ref_z = 0, 0
        local player = GetPlayer()
        if cam and cam.currentpos then
            ref_x, ref_z = cam.currentpos.x, cam.currentpos.z
        elseif player and player:IsValid() then
            ref_x, _, ref_z = player.Transform:GetWorldPosition()
        else
            return
        end

        -- 若镜头被拉高（如高空视野 Mod），自动按相机距离适度外扩视窗，避免屏幕四角露白
        local eff_r = base_radius
        if cam and type(cam.distance) == "number" and cam.distance > 34 then
            local extra = FLOOR((cam.distance - 30) / 5)
            eff_r = MIN(18, MAX(base_radius, base_radius + extra))
        end

        -- 计算当前薄霜系数：初雪阶段 (snow_pct < 0.33) 按地面实际覆雪上限平滑收敛，避免比原版路面更白
        local ground_snow_vis = MIN(1.0, snow_pct * 2.4)
        local cur_frost = MIN(frost_target, ground_snow_vis * frost_target)

        local was_active = state.active
        state.active = true
        if state.poll_task == nil then
            state.poll_task = world:DoPeriodicTask(POLL_INTERVAL, function()
                EvaluateAndUpdate(false)
            end)
        end
        ApplyFrostToAll(cur_frost)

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
        state.last_frost = -1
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

        -- 纯事件驱动唤醒：无积雪时零定时器运行（0.000ms）；地面产生积雪后自动启动低频视窗滑窗，融雪或入春立即销毁定时器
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
