-- ============================================================================
-- 雪天道路清晰显示 (Snow Road Visibility) - modmain.lua
-- 适用于《饥荒：单机版》（本体 / 巨人国 / 海难 / 哈姆雷特，API Version 6）
-- ============================================================================

Assets =
{
    Asset("SHADER", "shaders/road_cobble_clear.ksh"),
    Asset("SHADER", "shaders/road_cobble_natural.ksh"),
    Asset("SHADER", "shaders/road_cobble_light.ksh"),
    Asset("SHADER", "shaders/road_trail_clear.ksh"),
    Asset("SHADER", "shaders/road_trail_natural.ksh"),
    Asset("SHADER", "shaders/road_trail_light.ksh"),
    Asset("ANIM", "anim/snow_road_tiles.zip"),
}

local snow_style = GetModConfigData("snow_style") or "natural"
if snow_style ~= "clear" and snow_style ~= "natural" and snow_style ~= "light" then
    snow_style = "natural"
end

local enable_natural_trails = GetModConfigData("enable_natural_trails") ~= false
local enable_natural_cobble = GetModConfigData("enable_natural_cobble") ~= false
local enable_turf_road = GetModConfigData("enable_turf_road") ~= false
local enable_turf_cobbleroad = GetModConfigData("enable_turf_cobbleroad") ~= false
local view_radius_tiles = GetModConfigData("view_radius_tiles") or 10

-- ============================================================================
-- 1. 自然道路（小径 & 自然卵石路）底层着色器注入
-- 注意：gamelogic.lua:DoInitGame 在 GamePostInit 之前执行，且先调 SetStripEffect
-- 再调 SetStripTextures（由第二个贴图参数区分 roadnoise 与 pathnoise），
-- 因此必须在 ModManager:RegisterPrefabs 阶段完成对 RoadManager.SetStripTextures 的包装，
-- 并向 SetStripEffect 传入 resolvefilepath 解析后的完整路径（C++ ResourceManager 键名）。
-- ============================================================================

if enable_natural_trails or enable_natural_cobble then
    local cobble_ksh_rel = "shaders/road_cobble_" .. snow_style .. ".ksh"
    local trail_ksh_rel = "shaders/road_trail_" .. snow_style .. ".ksh"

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

        -- 每次 RegisterPrefabs 更新当前生效的着色器路径配置（支持主菜单改配置重进档立即生效）
        GLOBAL.rawset(target, "_srv_enable_cobble", enable_natural_cobble)
        GLOBAL.rawset(target, "_srv_enable_trail", enable_natural_trails)
        GLOBAL.rawset(target, "_srv_cobble_ksh", GLOBAL.resolvefilepath(cobble_ksh_rel))
        GLOBAL.rawset(target, "_srv_trail_ksh", GLOBAL.resolvefilepath(trail_ksh_rel))

        if GLOBAL.rawget(target, "_srv_roadmgr_hooked") then
            return
        end
        GLOBAL.rawset(target, "_srv_roadmgr_hooked", true)

        local old_set_strip_textures = target.SetStripTextures
        if type(old_set_strip_textures) == "function" then
            target.SetStripTextures = function(rself, strip, base_tex, noise_tex, mini_tex, ...)
                local ret = old_set_strip_textures(rself, strip, base_tex, noise_tex, mini_tex, ...)
                if type(noise_tex) == "string" then
                    if GLOBAL.rawget(target, "_srv_enable_cobble") and string.find(noise_tex, "roadnoise", 1, true) ~= nil then
                        local ksh = GLOBAL.rawget(target, "_srv_cobble_ksh")
                        if type(ksh) == "string" then
                            rself:SetStripEffect(strip, ksh)
                        end
                    elseif GLOBAL.rawget(target, "_srv_enable_trail") and string.find(noise_tex, "pathnoise", 1, true) ~= nil then
                        local ksh = GLOBAL.rawget(target, "_srv_trail_ksh")
                        if type(ksh) == "string" then
                            rself:SetStripEffect(strip, ksh)
                        end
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
