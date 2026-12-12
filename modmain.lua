-- ============================================================================
-- 雪天道路清晰显示 (Snow Road Visibility) - modmain.lua
-- 适用于《饥荒：单机版》（本体 / 巨人国 / 海难 / 哈姆雷特，API Version 6）
-- ============================================================================

local snow_style = GetModConfigData("snow_style") or "natural"
if snow_style ~= "clear" and snow_style ~= "natural" and snow_style ~= "light" then
    snow_style = "natural"
end

local enable_natural_trails = GetModConfigData("enable_natural_trails") ~= false
local enable_natural_cobble = GetModConfigData("enable_natural_cobble") ~= false
local enable_turf_road = GetModConfigData("enable_turf_road") ~= false
local enable_turf_cobbleroad = GetModConfigData("enable_turf_cobbleroad") ~= false
local view_radius_tiles = GetModConfigData("view_radius_tiles") or 10

local cobble_ksh_rel = "shaders/road_cobble_" .. snow_style .. ".ksh"
local trail_ksh_rel = "shaders/road_trail_" .. snow_style .. ".ksh"
local turf_anim_rel = "anim/snow_road_" .. snow_style .. ".zip"

-- 按当前配置仅预载实际启用的单一风格着色器与图集，节省约 22 MB 32 位内存/显存与启动解压耗时
Assets = {}
if enable_natural_cobble then
    table.insert(Assets, Asset("SHADER", cobble_ksh_rel))
end
if enable_natural_trails then
    table.insert(Assets, Asset("SHADER", trail_ksh_rel))
    table.insert(Assets, Asset("IMAGE", "images/trail_edge_soft.tex"))
    table.insert(Assets, Asset("IMAGE", "images/trail_corner_soft.tex"))
    table.insert(Assets, Asset("IMAGE", "images/trail_endcap_soft.tex"))
end
if enable_turf_road or enable_turf_cobbleroad then
    table.insert(Assets, Asset("ANIM", turf_anim_rel))
end

-- ============================================================================
-- 1. 自然道路（小径 & 自然卵石路）底层着色器与无拉伸径向遮罩注入
-- 说明：
-- - 原版对自然小径调用 GenerateVB(..., false) 会将 roadedge.tex 沿整条小径纵向拉伸数十倍，
--   若使用阶跃边贴图会导致出现双轨平行线与黑头尾块。
-- - 本模块在 SetStripTextures 阶段将小径的 EDGES/CORNERS/ENDS 形状贴图替换为纵向无关的
--   平滑径向遮罩 trail_*_soft.tex，并在世界空间结合 snow.tex 雪团与 pathnoise.tex 笔触渲染。
-- ============================================================================

if enable_natural_trails or enable_natural_cobble then
    local function HookRoadManagerInstance()
        local rm = GLOBAL.rawget(GLOBAL, "RoadManager")
        if rm == nil then
            return
        end
        local mt = GLOBAL.getmetatable(rm)
        local target = (mt and type(mt.__index) == "table") and mt.__index or rm
        if type(target) ~= "table" then
            return
        end

        GLOBAL.rawset(target, "_srv_enable_cobble", enable_natural_cobble)
        GLOBAL.rawset(target, "_srv_enable_trail", enable_natural_trails)
        GLOBAL.rawset(target, "_srv_cobble_ksh", enable_natural_cobble and GLOBAL.resolvefilepath(cobble_ksh_rel) or nil)
        GLOBAL.rawset(target, "_srv_trail_ksh", enable_natural_trails and GLOBAL.resolvefilepath(trail_ksh_rel) or nil)
        GLOBAL.rawset(target, "_srv_trail_edge_tex", enable_natural_trails and GLOBAL.resolvefilepath("images/trail_edge_soft.tex") or nil)
        GLOBAL.rawset(target, "_srv_trail_corner_tex", enable_natural_trails and GLOBAL.resolvefilepath("images/trail_corner_soft.tex") or nil)
        GLOBAL.rawset(target, "_srv_trail_endcap_tex", enable_natural_trails and GLOBAL.resolvefilepath("images/trail_endcap_soft.tex") or nil)

        if GLOBAL.rawget(target, "_srv_roadmgr_hooked") then
            return
        end
        GLOBAL.rawset(target, "_srv_roadmgr_hooked", true)

        local road_strips = GLOBAL.ROAD_STRIPS
        local old_set_strip_textures = target.SetStripTextures
        if type(old_set_strip_textures) == "function" then
            target.SetStripTextures = function(rself, strip, base_tex, noise_tex, mini_tex, ...)
                local is_cobble = type(noise_tex) == "string"
                    and GLOBAL.rawget(target, "_srv_enable_cobble")
                    and string.find(noise_tex, "roadnoise", 1, true) ~= nil
                local is_trail = (not is_cobble)
                    and type(noise_tex) == "string"
                    and GLOBAL.rawget(target, "_srv_enable_trail")
                    and string.find(noise_tex, "pathnoise", 1, true) ~= nil

                if is_trail and type(road_strips) == "table" then
                    if strip == road_strips.EDGES then
                        base_tex = GLOBAL.rawget(target, "_srv_trail_edge_tex") or base_tex
                    elseif strip == road_strips.CORNERS then
                        base_tex = GLOBAL.rawget(target, "_srv_trail_corner_tex") or base_tex
                    elseif strip == road_strips.ENDS then
                        base_tex = GLOBAL.rawget(target, "_srv_trail_endcap_tex") or base_tex
                    end
                end

                local ret = old_set_strip_textures(rself, strip, base_tex, noise_tex, mini_tex, ...)
                if is_cobble then
                    local ksh = GLOBAL.rawget(target, "_srv_cobble_ksh")
                    if type(ksh) == "string" then
                        rself:SetStripEffect(strip, ksh)
                    end
                elseif is_trail then
                    local ksh = GLOBAL.rawget(target, "_srv_trail_ksh")
                    if type(ksh) == "string" then
                        rself:SetStripEffect(strip, ksh)
                    end
                end
                return ret
            end
        end
    end

    local modmgr = GLOBAL.rawget(GLOBAL, "ModManager")
    if modmgr ~= nil and not GLOBAL.rawget(modmgr, "_srv_regprefabs_hooked") then
        GLOBAL.rawset(modmgr, "_srv_regprefabs_hooked", true)
        local old_register_prefabs = modmgr.RegisterPrefabs
        modmgr.RegisterPrefabs = function(mself, ...)
            local ret = old_register_prefabs(mself, ...)
            HookRoadManagerInstance()
            return ret
        end
    end
    HookRoadManagerInstance()
end

-- ============================================================================
-- 2. 人工铺设加速道路（卵石路地皮窄小路 & 哈姆雷特石板路地皮）视口滑窗对象池
-- ============================================================================

if enable_turf_road or enable_turf_cobbleroad then
    local SnowRoadManager = GLOBAL.require("snow_road_manager")
    SnowRoadManager.Install({
        snow_style = snow_style,
        enable_turf_road = enable_turf_road,
        enable_turf_cobbleroad = enable_turf_cobbleroad,
        view_radius_tiles = view_radius_tiles,
    })

    AddPrefabPostInit("world", function(inst)
        if SnowRoadManager.OnWorldCreated then
            SnowRoadManager.OnWorldCreated(inst)
        end
    end)

    AddSimPostInit(function()
        if SnowRoadManager.OnSimReady then
            SnowRoadManager.OnSimReady()
        end
    end)
end
