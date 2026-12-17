--- Cleaning modes and suction levels.
---
--- These live apart from init.lua so that the offline tests can exercise them
--- without a hub: the classifier below has an order to it that is easy to get
--- subtly wrong, and wrong here means the app shows a mode the vacuum is not in.
local M = {}

--- Suction codes. 110 is SmartPlan rather than a suction level of its own, and
--- the mistake that costs time is reading it as "max plus": that is 108.
--- 105 and 109 both mean the fan is off, which is what mop-only cleaning uses.
M.SUCTION_FROM_CODE = {
    [101] = "quiet", [102] = "balanced", [103] = "turbo", [104] = "max",
    [108] = "maxPlus", [110] = "smartPlan",
    [105] = "off", [109] = "off", [106] = "custom",
}

M.SUCTION_TO_CODE = {
    quiet = 101, balanced = 102, turbo = 103, max = 104,
    maxPlus = 108, smartPlan = 110,
}

--- The high-level cleaning modes are not a setting of their own: each one is a
--- particular (fan, water, route) triple, written in one go with
--- set_clean_motor_mode. These are the triples the Roborock app itself sends.
M.CLEAN_MODE = {
    vacuum    = { fan_power = 102, water_box_mode = 200, mop_mode = 300 },
    vacAndMop = { fan_power = 102, water_box_mode = 202, mop_mode = 300 },
    mop       = { fan_power = 105, water_box_mode = 202, mop_mode = 300 },
    smartPlan = { fan_power = 110, water_box_mode = 209, mop_mode = 306 },
}

--- Read the mode back out of the triple.
---
--- The vacuum will happily hold a combination the app has no tab for -- the
--- water turned down inside a vacuum-and-mop run, say -- so this asks what is
--- true of the triple rather than looking for an exact match. The order is the
--- whole of it: SmartPlan and custom claim the triple outright, water off means
--- there is no mopping going on, fan off means there is no vacuuming going on,
--- and what is left is both at once.
function M.clean_mode(status)
    local fan, water, route = status.fan_power, status.water_box_mode, status.mop_mode
    if fan == 110 or route == 306 then return "smartPlan" end
    if fan == 106 or water == 204 or route == 302 then return "custom" end
    if water == 200 then return "vacuum" end
    if fan == 105 or fan == 109 then return "mop" end
    return "vacAndMop"
end

function M.suction(fan_power)
    return M.SUCTION_FROM_CODE[fan_power] or "custom"
end

return M
