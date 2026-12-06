name = "雪天道路清晰显示"
description = "提高冬季下雪天各类加速道路的可见度，告别白茫茫一片找不到路的烦恼。\n\n· 全面覆盖：自然生成的小径、自然卵石路（含猪王大道）、玩家铺设的卵石路与哈姆雷特石板路地皮。\n· 自然过渡：提供「自然清雪 / 完全无雪 / 轻度透雪」三档雪效过渡，人工卵石路严格保留原版蜿蜒窄小路形态与边缘积雪渐变，绝不变成生硬的整块方砖。\n· 性能卓越：非雪天零开销；自然道路由底层着色器渲染，人工道路采用视口对象池复用且不写存档。"
author = "Fuliez"
version = "1.1.0"

forumthread = ""

api_version = 6

dont_starve_compatible = true
reign_of_giants_compatible = true
shipwrecked_compatible = true
hamlet_compatible = true

icon_atlas = "modicon.xml"
icon = "modicon.tex"

priority = 0

configuration_options =
{
    {
        name = "snow_style",
        label = "雪天道路风格",
        options =
        {
            { description = "自然清雪", data = "natural" },
            { description = "完全无雪", data = "clear" },
            { description = "轻度透雪", data = "light" },
        },
        default = "natural",
    },
    {
        name = "enable_natural_trails",
        label = "自然小径增强",
        options =
        {
            { description = "开启", data = true },
            { description = "关闭", data = false },
        },
        default = true,
    },
    {
        name = "enable_natural_cobble",
        label = "自然卵石路",
        options =
        {
            { description = "开启", data = true },
            { description = "关闭", data = false },
        },
        default = true,
    },
    {
        name = "enable_turf_road",
        label = "人工卵石路",
        options =
        {
            { description = "开启", data = true },
            { description = "关闭", data = false },
        },
        default = true,
    },
    {
        name = "enable_turf_cobbleroad",
        label = "哈姆雷特石路",
        options =
        {
            { description = "开启", data = true },
            { description = "关闭", data = false },
        },
        default = true,
    },
    {
        name = "view_radius_tiles",
        label = "人工路渲染距",
        options =
        {
            { description = "标准 (10格)", data = 10 },
            { description = "远景 (13格)", data = 13 },
            { description = "紧凑 (8格)", data = 8 },
        },
        default = 10,
    },
}
