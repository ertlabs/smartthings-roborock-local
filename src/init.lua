local Driver = require "st.driver"
local capabilities = require "st.capabilities"
local log = require "log"

local discovery = require "discovery"
local roborock = require "roborock"
local modes = require "modes"

local consumables = capabilities["valleyresearch51028.roborockConsumables"]
local clean_mode_cap = capabilities["valleyresearch51028.roborockCleanMode"]
local suction_cap = capabilities["valleyresearch51028.roborockSuction"]
local room_cap = capabilities["valleyresearch51028.roborockRoom"]
local station_cap = capabilities["valleyresearch51028.roborockStation"]

-- Bump both of these together whenever profiles/*.yaml changes, and RENAME the
-- profile: try_update_metadata matches on the name, and asked to move a device
-- to the name it is already on the platform reports success and does nothing.
local PROFILE_NAME = "roborock-vacuum-v6"
local PROFILE_REV = 6

--- Which segment of the vacuum's map each room is.
---
--- This map belongs to one home and will be wrong in any other. The segment
--- numbers come from the vacuum itself (`get_room_mapping`, which answers
--- locally); the names come from the Roborock account and are not on the
--- device at all, which is why they are written down here rather than read.
--- README explains how to regenerate both, and the room names in the
--- capability's own list have to be changed to match.
local ROOM_SEGMENT = {
    salon = 16,
    antre = 17,
    yatakOdasi = 18,
    cocukOdasi = 20,
    mutfak = 21,
    calismaOdasi = 22,
}

-- How long each consumable is meant to last, in seconds. The device reports
-- time *used*; what belongs on screen is the share left.
local CONSUMABLE_LIFE = {
    main_brush_work_time = 1080000,  -- 300 hours
    side_brush_work_time = 720000,   -- 200 hours
    filter_work_time = 540000,       -- 150 hours
    sensor_dirty_time = 108000,      --  30 hours
}

--- The device's state codes, mapped onto the operating states the capability
--- allows. Codes the vacuum has never reported are included anyway, because
--- the point of a status reading is the unusual day.
local STATE = {
    [1] = "running",          -- starting
    [2] = "stopped",          -- charger disconnected
    [3] = "stopped",          -- idle
    [4] = "running",          -- remote control active
    [5] = "running",          -- cleaning
    [6] = "seekingCharger",   -- returning home
    [7] = "running",          -- manual mode
    [8] = "charging",
    [9] = "unableToCompleteOperation",  -- charging problem
    [10] = "paused",
    [11] = "running",         -- spot cleaning
    [12] = "stuck",           -- error; refined below from the error fields
    [13] = "stopped",         -- shutting down
    [14] = "stopped",         -- updating
    [15] = "seekingCharger",  -- docking
    [16] = "running",         -- going to target
    [17] = "running",         -- zoned cleaning
    [18] = "running",         -- segment cleaning
    [22] = "docked",          -- emptying the bin
    [23] = "docked",          -- washing the mop
    [25] = "docked",          -- washing the mop
    [26] = "seekingCharger",  -- going to wash the mop
    [28] = "stopped",         -- in call
    [29] = "running",         -- mapping
    [32] = "running",         -- patrol
    [33] = "docked",          -- attaching the mop
    [34] = "docked",          -- detaching the mop
    [100] = "docked",         -- charging complete
    [103] = "stopped",        -- locked
    [202] = "docked",         -- air drying stopping
    [6301] = "running", [6302] = "running", [6303] = "running",
    [6304] = "running", [6305] = "running", [6306] = "running",
    [6307] = "running", [6308] = "running", [6309] = "running",
    [6310] = "docked",        -- back to dock, washing the duster
}

--- Copy-and-paste picks up stray spaces and newlines, and a local key with one
--- on the end is not the key any more, which fails as a decryption error
--- rather than as anything that points at the setting.
local function trim(value)
    if type(value) ~= "string" then return value end
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function settings(device)
    local p = device.preferences or {}
    return trim(p.ipAddress), trim(p.localKey)
end

local function configured(device)
    local ip, key = settings(device)
    return ip and ip ~= "" and key and key ~= ""
end

--- Report the shape of the key -- its length and its two end characters, not
--- the key -- so that a truncated or padded setting is read off the log
--- instead of guessed at. A Roborock local key is 16 characters.
local function report_key_shape(device, key)
    if type(key) ~= "string" or #key == 0 then
        log.warn("the local key setting is empty")
        return
    end
    local shape = #key .. " characters, starts '" .. key:sub(1, 1) ..
                  "', ends '" .. key:sub(-1) .. "'"
    if #key == 16 then
        log.info("local key looks right: " .. shape)
    else
        log.warn("local key is the wrong length (" .. shape ..
                 "); a Roborock local key is 16 characters")
    end
end

---------------------------------------------------------------------------
-- emitting
---------------------------------------------------------------------------

--- Error 12 is the device saying "something is wrong" without saying what.
--- The specific fields say more, so they get the last word.
local function operating_state(status)
    local state = STATE[status.state]
    if status.state == 12 or state == nil then
        if status.water_shortage_status == 1 then return "waterTankEmpty" end
        if status.water_box_status == 0 then return "waterTankMissing" end
        if state == nil then
            log.warn("unmapped state code from the vacuum: " .. tostring(status.state))
            return "stopped"
        end
        return "stuck"
    end
    return state
end

local function percent_left(used, total)
    if type(used) ~= "number" then return nil end
    local left = math.floor(((total - used) / total) * 100 + 0.5)
    if left < 0 then return 0 end
    if left > 100 then return 100 end
    return left
end

--- What the dock is busy with, in the order that matters: an error first,
--- then whichever job is running. The vacuum reports these as separate flags
--- rather than as one state, so they are read as flags. The text is plain
--- rather than an enum because these two rows are only ever read, and an enum
--- with no labels of its own would show its bare keys.
local function station_text(status)
    if (status.dock_error_status or 0) ~= 0 then
        return "Error " .. tostring(status.dock_error_status)
    end
    if (status.dust_collection_status or 0) ~= 0 then return "Emptying the dust bin" end
    if (status.wash_status or 0) ~= 0 or (status.wash_phase or 0) ~= 0 then
        return "Washing the mop"
    end
    if (status.dry_status or 0) ~= 0 then return "Drying the mop" end
    return "Idle"
end

--- This is the vacuum's own water box, not the dock's clean and dirty tanks:
--- the vacuum does not report those over the local protocol.
local function water_text(status)
    if (status.water_box_status or 0) == 0 then return "Tank not fitted" end
    if (status.water_shortage_status or 0) ~= 0 then return "Empty" end
    return "OK"
end

local function emit_status(device, status)
    if type(status) ~= "table" then return end

    device:emit_event(capabilities.robotCleanerOperatingState.operatingState(
        operating_state(status)))

    if type(status.battery) == "number" then
        device:emit_event(capabilities.battery.battery(status.battery))
    end

    if type(status.fan_power) == "number" then
        device:emit_event(clean_mode_cap.cleanMode(modes.clean_mode(status)))
        device:emit_event(suction_cap.suction(modes.suction(status.fan_power)))

        -- Suction and the cleaning mode travel in one command, so changing
        -- either means resending all three fields. Keep the last reading to
        -- resend from, or setting the suction would quietly reset the water.
        device:set_field("motor_mode", {
            fan_power = status.fan_power,
            water_box_mode = status.water_box_mode,
            mop_mode = status.mop_mode,
        }, { persist = true })
    end

    if status.dock_type ~= nil then
        device:emit_event(station_cap.station(station_text(status)))
        device:emit_event(station_cap.water(water_text(status)))
    end

    if status.error_code ~= nil and status.error_code ~= 0 then
        log.warn("the vacuum reports error code " .. tostring(status.error_code))
    end
end

local function emit_consumables(device, consumable)
    if type(consumable) ~= "table" then return end

    local filter = percent_left(consumable.filter_work_time,
                                CONSUMABLE_LIFE.filter_work_time)
    if filter then
        device:emit_event(capabilities.filterState.filterLifeRemaining(filter))
    end

    local main = percent_left(consumable.main_brush_work_time,
                              CONSUMABLE_LIFE.main_brush_work_time)
    if main then
        device:emit_event(consumables.mainBrush({ value = main, unit = "%" }))
    end

    local side = percent_left(consumable.side_brush_work_time,
                              CONSUMABLE_LIFE.side_brush_work_time)
    if side then
        device:emit_event(consumables.sideBrush({ value = side, unit = "%" }))
    end

    local sensors = percent_left(consumable.sensor_dirty_time,
                                 CONSUMABLE_LIFE.sensor_dirty_time)
    if sensors then
        device:emit_event(consumables.sensors({ value = sensors, unit = "%" }))
    end
end

--- An enum attribute with no value yet is not drawn at all: the app shows a
--- bare dash and no way to pick anything, which is how the room list looked
--- before this. A starting value is what makes the control appear.
---
--- This asks what the attribute holds rather than remembering that it has run
--- once. An event for a capability the device's current profile does not carry
--- yet is dropped on the floor, and a profile change takes a moment to land --
--- so the first attempt after adding a capability misses, and a flag would
--- make that miss permanent.
local function seed_picker(device, capability, attribute, value)
    local ok, current = pcall(function()
        return device:get_latest_state("main", capability.ID, attribute)
    end)
    if ok and current ~= nil then return end
    device:emit_event(capability[attribute](value))
end

local function seed_pickers(device)
    seed_picker(device, room_cap, "lastRoom", "none")
    seed_picker(device, consumables, "lastReset", "none")
    seed_picker(device, station_cap, "lastStationAction", "none")
end

---------------------------------------------------------------------------
-- polling
---------------------------------------------------------------------------

local function poll(device)
    if not configured(device) then
        device:offline()
        return
    end
    local ip, key = settings(device)
    report_key_shape(device, key)

    local status, err = roborock.first(ip, key, "get_status")
    if not status then
        log.warn("could not read the vacuum: " .. tostring(err))
        device:offline()
        return
    end
    device:online()
    seed_pickers(device)
    emit_status(device, status)

    -- Consumables change by the hour, not by the minute, but they come from a
    -- second connection either way, so there is nothing to save by skipping
    -- them and a stale reading would be worse than a slow one.
    local consumable, consumable_err = roborock.first(ip, key, "get_consumable")
    if consumable then
        emit_consumables(device, consumable)
    else
        log.warn("could not read the consumables: " .. tostring(consumable_err))
    end
end

local function stop_polling(device)
    local timer = device:get_field("poll_timer")
    if timer then
        device.thread:cancel_timer(timer)
        device:set_field("poll_timer", nil)
    end
end

local function start_polling(device)
    stop_polling(device)
    local interval = (device.preferences or {}).pollingInterval or 60
    local timer = device.thread:call_on_schedule(interval, function()
        poll(device)
    end, "vacuum poll")
    device:set_field("poll_timer", timer)
end

--- A device stays on the profile version it was created with. Updating the
--- driver does not move it, and for an already paired device the hub sends
--- infoChanged rather than init, so this runs from both.
local function ensure_current_profile(device)
    if device:get_field("profile_rev") == PROFILE_REV then return end
    local ok, err = pcall(function()
        device:try_update_metadata({ profile = PROFILE_NAME })
    end)
    if ok then
        device:set_field("profile_rev", PROFILE_REV, { persist = true })
    else
        log.warn("could not move the device to the current profile: " .. tostring(err))
    end
end

---------------------------------------------------------------------------
-- commands
---------------------------------------------------------------------------

--- Send one command and read the vacuum straight afterwards.
--- The delay is there because the vacuum reports the state it is leaving for a
--- second or two after it accepts a command.
local function send(device, method, params, label)
    if not configured(device) then
        log.warn("cannot " .. label .. ": the IP address or local key is missing")
        return false
    end
    local ip, key = settings(device)
    local result, err = roborock.call(ip, key, method, params)
    if not result then
        log.warn(label .. " failed: " .. tostring(err))
        return false
    end
    device.thread:call_with_delay(3, function() poll(device) end, label .. " follow-up")
    return true
end

local function start_handler(_, device)
    send(device, "app_start", {}, "start cleaning")
end

local function pause_handler(_, device)
    send(device, "app_pause", {}, "pause")
end

local function go_home_handler(_, device)
    send(device, "app_charge", {}, "return to the dock")
end

--- Resetting a consumable tells the vacuum the part has been replaced and puts
--- its counter back to zero. There is no undo, so each of these is wired to
--- its own button rather than to one that resets everything.
local function reset_consumable(device, field, label)
    send(device, "reset_consumable", { field }, "reset " .. label)
end

--- One command for all three, because three buttons on the device screen is
--- three rows and the app will not put a button on the same row as its value.
local RESET_FIELD = {
    mainBrush = { "main_brush_work_time", "the main brush" },
    sideBrush = { "side_brush_work_time", "the side brush" },
    sensors = { "sensor_dirty_time", "the sensors" },
}

--- "none" is a real command value here, and it has to be, because leaving one
--- of these pages without choosing sends the attribute's current value back as
--- a command: without it the platform rejects the call and the app shows a
--- network error. It also means the value these attributes hold is a value the
--- app can replay at any time, so they are left at "none" rather than
--- remembering what was last chosen. Remembering would turn backing out of the
--- page into a second reset -- and a reset cannot be undone.
local function reset_handler(_, device, command)
    local part = (command.args or {}).part
    if part == "none" then return end
    local target = RESET_FIELD[part]
    if not target then
        log.warn("not a part this driver knows: " .. tostring(part))
        return
    end
    reset_consumable(device, target[1], target[2])
end

--- Both of these go out as set_clean_motor_mode, the one command the vacuum
--- accepts for this. It takes a list holding a single object.
local function set_clean_mode_handler(_, device, command)
    local wanted = (command.args or {}).mode
    local params = modes.CLEAN_MODE[wanted]
    if not params then
        log.warn("not a cleaning mode this driver knows: " .. tostring(wanted))
        return
    end
    send(device, "set_clean_motor_mode", { params },
         "set the cleaning mode to " .. tostring(wanted))
end

local function set_suction_handler(_, device, command)
    local wanted = (command.args or {}).level
    local code = modes.SUCTION_TO_CODE[wanted]
    if not code then
        log.warn("not a suction level this driver knows: " .. tostring(wanted))
        return
    end

    -- SmartPlan is a whole mode rather than a suction level, so asking for it
    -- here means the mode, water and route the vacuum expects alongside it.
    local params
    if wanted == "smartPlan" then
        params = modes.CLEAN_MODE.smartPlan
    else
        local last = device:get_field("motor_mode") or modes.CLEAN_MODE.vacAndMop
        params = {
            fan_power = code,
            water_box_mode = last.water_box_mode or 202,
            mop_mode = last.mop_mode or 300,
        }
    end
    send(device, "set_clean_motor_mode", { params },
         "set the suction to " .. tostring(wanted))
end

--- Cleaning one room. The vacuum takes a list of segment numbers, so this
--- could send several at once; one at a time is what a routine can express.
--- See the note on reset_handler: "none" means the page was left without a
--- choice, and the room is not remembered afterwards, so that backing out of
--- the page can never start a second clean.
local function clean_room_handler(_, device, command)
    local wanted = (command.args or {}).room
    if wanted == "none" then return end
    local segment = ROOM_SEGMENT[wanted]
    if not segment then
        log.warn("not a room this driver knows: " .. tostring(wanted))
        return
    end
    send(device, "app_segment_clean", { { segments = { segment } } },
         "clean " .. tostring(wanted))
end

--- Emptying the dust bin and washing the mop finish on their own, so neither
--- gets a stop. Drying runs for hours, so that one does.
local STATION_COMMAND = {
    emptyDust  = { "app_start_collect_dust", {}, "empty the dust bin" },
    washMop    = { "app_start_wash", {}, "wash the mop" },
    dry        = { "app_set_dryer_status", { { status = 1 } }, "start drying" },
    stopDrying = { "app_set_dryer_status", { { status = 0 } }, "stop drying" },
}

--- See the note on reset_handler for why "none" is a command value here, and
--- why the chosen action is not remembered afterwards.
local function run_station_handler(_, device, command)
    local wanted = (command.args or {}).action
    if wanted == "none" then return end
    local target = STATION_COMMAND[wanted]
    if not target then
        log.warn("not a station action this driver knows: " .. tostring(wanted))
        return
    end
    send(device, target[1], target[2], target[3])
end

local function refresh_handler(_, device)
    poll(device)
end

---------------------------------------------------------------------------
-- lifecycle
---------------------------------------------------------------------------

local function device_init(_, device)
    ensure_current_profile(device)
    seed_pickers(device)
    if configured(device) then
        poll(device)
        start_polling(device)
    else
        device:offline()
        log.info("waiting for the IP address and local key to be filled in")
    end
end

local function device_removed(_, device)
    stop_polling(device)
end

local function info_changed(_, device)
    ensure_current_profile(device)
    seed_pickers(device)
    if configured(device) then
        poll(device)
        start_polling(device)
    else
        stop_polling(device)
        device:offline()
    end
end

local driver = Driver("roborock-vacuum", {
    discovery = discovery.handle_discovery,
    lifecycle_handlers = {
        init = device_init,
        removed = device_removed,
        infoChanged = info_changed,
    },
    capability_handlers = {
        [capabilities.robotCleanerOperatingState.ID] = {
            [capabilities.robotCleanerOperatingState.commands.start.NAME] = start_handler,
            [capabilities.robotCleanerOperatingState.commands.pause.NAME] = pause_handler,
            [capabilities.robotCleanerOperatingState.commands.goHome.NAME] = go_home_handler,
        },
        [capabilities.filterState.ID] = {
            [capabilities.filterState.commands.resetFilter.NAME] = function(_, device)
                reset_consumable(device, "filter_work_time", "the filter")
            end,
        },
        [consumables.ID] = {
            resetConsumable = reset_handler,
        },
        [clean_mode_cap.ID] = {
            setCleanMode = set_clean_mode_handler,
        },
        [suction_cap.ID] = {
            setSuction = set_suction_handler,
        },
        [room_cap.ID] = {
            cleanRoom = clean_room_handler,
        },
        [station_cap.ID] = {
            runStation = run_station_handler,
        },
        [capabilities.refresh.ID] = {
            [capabilities.refresh.commands.refresh.NAME] = refresh_handler,
        },
    },
})

driver:run()
