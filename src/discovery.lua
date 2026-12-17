local log = require "log"

local M = {}

-- The vacuum is not discoverable in any useful sense. It announces nothing on
-- the LAN that carries its local key, and the key is the whole problem: it
-- only exists in the Roborock cloud account. So discovery creates one device
-- and the IP address and key are typed into its settings afterwards.
function M.handle_discovery(driver, _, should_continue)
    if #driver:get_devices() > 0 then
        log.info("the vacuum has already been added; nothing to discover")
        return
    end
    if should_continue and not should_continue() then return end

    log.info("creating the vacuum; fill in its IP address and local key in settings")
    driver:try_create_device({
        type = "LAN",
        device_network_id = "roborock-vacuum-" .. tostring(os.time()),
        label = "Roborock",
        profile = "roborock-vacuum-v3",
        manufacturer = "Roborock",
        model = "roborock.vacuum.a87",
        vendor_provided_label = "Roborock Qrevo MaxV",
    })
end

return M
