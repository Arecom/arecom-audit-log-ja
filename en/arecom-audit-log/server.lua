--------------------------------------------------------------------------------
-- arecom-audit-log: Inventory operation log collection script
--------------------------------------------------------------------------------
-- This script collects logs from the following sources:
--
-- [ox_inventory]
--   - swapItems  : Item moves/swaps (between inventories, drops, etc.)
--   - buyItem    : Item purchases from shops
--   - craftItem  : Item crafting at crafting benches
--   - createItem : Item additions to inventories (all item creation including above)
--
-- [External scripts]
--   - Project scripts that call exports.ox_inventory:AddItem()
--   - Caller is identified in the createItem hook via GetInvokingResource()
--   - Caller script name is stored in log extra.invoker field
--
-- Log format: LTSV (Labeled Tab-Separated Values)
-- Output: logs/inventory_YYYY-MM-DD.log
--------------------------------------------------------------------------------

local RESOURCE_NAME = GetCurrentResourceName()
local META_KEYS = { 'serial', 'durability', 'quality' }
local Config = Config or {}
Config.Debug = Config.Debug == true
Config.OriginTtlMs = tonumber(Config.OriginTtlMs) or 15000

local resourcePresenceCache = {}  -- Cache for resource existence checks
local pendingOrigins = {}         -- Temporary storage for buyItem/craftItem origin data

--------------------------------------------------------------------------------
-- Utility functions
--------------------------------------------------------------------------------

local function sanitize(value)
    if value == nil then
        return ''
    end

    local text = tostring(value)
    text = text:gsub('[\t\r\n]', ' ')
    return text
end

local function debugLog(message)
    if Config.Debug then
        print(('[%s] %s'):format(RESOURCE_NAME, tostring(message)))
    end
end

local function formatTimestamp()
    local timestamp = os.date('%Y-%m-%d %H:%M:%S')
    return timestamp
end

local function getIdentifierByType(source, idType)
    local prefix = idType .. ':'

    for _, identifier in ipairs(GetPlayerIdentifiers(source)) do
        if identifier:sub(1, #prefix) == prefix then
            return identifier
        end
    end

    return ''
end

local function resolveCharId(source)
    if GetResourceState('qbx_core') ~= 'started' then
        return ''
    end

    local ok, player = pcall(function()
        return exports.qbx_core:GetPlayer(source)
    end)

    if ok and player and player.PlayerData and player.PlayerData.citizenid then
        return tostring(player.PlayerData.citizenid)
    end

    return ''
end

-- Checks whether the specified resource exists within the project.
-- Used to exclude item additions from external resources
-- (non-project scripts other than ox_inventory).
local function isProjectResource(resourceName)
    if not resourceName or resourceName == '' then
        return false
    end

    local cached = resourcePresenceCache[resourceName]
    if cached ~= nil then
        return cached
    end

    local path = GetResourcePath(resourceName)
    local exists = path ~= nil and path ~= ''
    resourcePresenceCache[resourceName] = exists
    return exists
end

local function buildMeta(metadata)
    if type(metadata) ~= 'table' then
        return ''
    end

    local parts = {}

    for i = 1, #META_KEYS do
        local key = META_KEYS[i]
        local value = metadata[key]

        if value ~= nil then
            parts[#parts + 1] = string.format('%s=%s', key, sanitize(value))
        end
    end

    if #parts == 0 then
        return ''
    end

    return table.concat(parts, ';')
end

local function inferInventoryType(inventoryId)
    if inventoryId == nil then
        return 'inv', ''
    end

    if type(inventoryId) == 'number' then
        return 'player', tostring(inventoryId)
    end

    local id = tostring(inventoryId)
    local prefix, rest = id:match('^([^:]+):(.+)$')

    if prefix and rest then
        return prefix, rest
    end

    return 'inv', id
end

local function formatInventory(invType, invId, dropId)
    if not invType then
        return ''
    end

    local id = invId

    if invType == 'drop' and dropId then
        id = dropId
    end

    if id == nil then
        id = ''
    end

    return string.format('%s:%s', sanitize(invType), sanitize(id))
end

local function formatPosition(source)
    local ped = GetPlayerPed(source)

    if not ped or ped == 0 then
        return ''
    end

    local coords = GetEntityCoords(ped)

    if not coords then
        return ''
    end

    return string.format('%.1f,%.1f,%.1f', coords.x, coords.y, coords.z)
end

--------------------------------------------------------------------------------
-- Build LTSV log line
-- Fields: time, action, id, discord, citid, from, →to, item, count, extra
--------------------------------------------------------------------------------
local function buildLtsv(entry)
    local source = tonumber(entry.source) or tonumber(entry.inventoryId) or 0
    local discord = getIdentifierByType(source, 'discord')
    local charId = resolveCharId(source)
    local fromInv = formatInventory(entry.fromType or entry.inventoryType, entry.fromInventory or entry.inventoryId, entry.dropId)
    local toInv = formatInventory(entry.toType, entry.toInventory, entry.dropId)
    local item = entry.item or (entry.fromSlot and entry.fromSlot.name) or entry.itemName or ''
    local count = entry.count or (entry.fromSlot and entry.fromSlot.count) or 0

    local fields = {
        'time:' .. sanitize(formatTimestamp()),
        'action:' .. sanitize(entry.action or ''),
        'id:' .. sanitize(source),
        'discord:' .. sanitize(discord),
        'citid:' .. sanitize(charId),
        'from:' .. sanitize(fromInv),
        '→to:' .. sanitize(toInv),
        'item:' .. sanitize(item),
        'count:' .. sanitize(count)
    }

    if entry.extra then
        for key, value in pairs(entry.extra) do
            fields[#fields + 1] = sanitize(key) .. ':' .. sanitize(value)
        end
    end

    return table.concat(fields, '\t')
end

local function appendLogLine(line)
    if not line or line == '' then
        return
    end

    local ok, err = pcall(function()
        exports[RESOURCE_NAME]:appendLine(line)
    end)

    if not ok then
        debugLog(('appendLine failed: %s'):format(tostring(err)))
    end
end

--------------------------------------------------------------------------------
-- Origin tracking helpers
-- In ox_inventory buyItem/craftItem hooks, the event fires before the item is
-- actually added. Store origin data temporarily and consume it in createItem.
--------------------------------------------------------------------------------

local function rememberOrigin(inventoryId, itemName, count, origin)
    local key = tostring(inventoryId or '')

    if key == '' or itemName == '' then
        return
    end

    origin.item = itemName
    origin.count = count
    origin.expiresAt = GetGameTimer() + Config.OriginTtlMs

    if not pendingOrigins[key] then
        pendingOrigins[key] = {}
    end

    pendingOrigins[key][#pendingOrigins[key] + 1] = origin
end

local function takeOrigin(inventoryId, itemName, count)
    local key = tostring(inventoryId or '')
    local list = pendingOrigins[key]

    if not list then
        return nil
    end

    local now = GetGameTimer()

    for i = #list, 1, -1 do
        local entry = list[i]

        if entry.expiresAt < now then
            table.remove(list, i)
        elseif entry.item == itemName and (entry.count == nil or entry.count == count) then
            table.remove(list, i)
            return entry
        end
    end

    if #list == 0 then
        pendingOrigins[key] = nil
    end

    return nil
end

--------------------------------------------------------------------------------
-- ox_inventory hook registration
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- [Log source: ox_inventory] swapItems hook
-- Trigger: Player moves/swaps items between inventories
-- Covered actions:
--   - Moves between player inventories
--   - Moves to/from storage (trunk, glovebox, stash, etc.)
--   - Picking up/placing drop items
--   - Passing items to other players
--------------------------------------------------------------------------------
exports.ox_inventory:registerHook('swapItems', function(payload)
    appendLogLine(buildLtsv(payload))
    return true
end)

--------------------------------------------------------------------------------
-- [Log source: ox_inventory] buyItem hook
-- Trigger: Player purchases an item from a shop
-- Covered actions:
--   - Purchases from ox_inventory shop system
--   - Currencies: money, bank, black_money, etc.
-- Note: This hook runs before purchase finalization, so origin data is stored
--       and actual logging is done in the later createItem hook.
--------------------------------------------------------------------------------
exports.ox_inventory:registerHook('buyItem', function(payload)
    local itemName = payload.itemName or (payload.fromSlot and payload.fromSlot.name) or ''

    if itemName == '' then
        return true
    end

    local fromInventory = payload.shopType and tostring(payload.shopType) or 'shop'

    if payload.shopId ~= nil and fromInventory ~= '' then
        fromInventory = fromInventory .. ':' .. tostring(payload.shopId)
    end

    rememberOrigin(payload.toInventory, itemName, payload.count, {
        action = 'buy',
        source = payload.source,
        fromType = 'shop',
        fromInventory = fromInventory,
        extra = {
            currency = payload.currency,
            price = payload.price,
            total = payload.totalPrice
        }
    })

    return true
end)

--------------------------------------------------------------------------------
-- [Log source: ox_inventory] craftItem hook
-- Trigger: Player crafts an item at a crafting bench
-- Covered actions:
--   - Item creation via ox_inventory crafting system
-- Note: This hook runs before craft finalization, so origin data is stored
--       and actual logging is done in the later createItem hook.
--------------------------------------------------------------------------------
exports.ox_inventory:registerHook('craftItem', function(payload)
    local recipe = payload.recipe or {}
    local itemName = recipe.name or ''

    if itemName == '' then
        return true
    end

    local count = type(recipe.count) == 'number' and recipe.count or nil
    local fromInventory = payload.benchId and tostring(payload.benchId) or 'bench'

    rememberOrigin(payload.toInventory, itemName, count, {
        action = 'craft',
        source = payload.source,
        fromType = 'craft',
        fromInventory = fromInventory,
        extra = {
            bench = payload.benchId,
            bench_index = payload.benchIndex
        }
    })

    return true
end)

--------------------------------------------------------------------------------
-- [Log source: ox_inventory + external scripts] createItem hook
-- Trigger: An item is added to an inventory
-- Covered actions:
--   - Item creation inside ox_inventory (results of buyItem/craftItem)
--   - exports.ox_inventory:AddItem() calls from external scripts
--
-- Logged cases:
--   1. Item additions coming from buyItem/craftItem hooks (with origin data)
--   2. Item additions from project scripts (invoker resource exists)
--
-- Excluded cases:
--   - Direct calls from external resources outside ox_inventory
--     (validated by isProjectResource()).
--
-- Invoker resolution:
--   Use GetInvokingResource() to resolve caller resource name and store it
--   as extra.invoker in the log entry.
--------------------------------------------------------------------------------
exports.ox_inventory:registerHook('createItem', function(payload)
    local itemName = payload.item and payload.item.name or ''

    if itemName == '' then
        return
    end

    local origin = takeOrigin(payload.inventoryId, itemName, payload.count)
    local toType, toInventory = inferInventoryType(payload.inventoryId)
    local invoker = GetInvokingResource()
    local isProjectInvoker = invoker and isProjectResource(invoker) or false

    if not origin and invoker and not isProjectInvoker then
        return
    end

    local entry = {
        action = origin and origin.action or 'add',
        source = origin and origin.source or payload.inventoryId,
        fromType = origin and origin.fromType or 'script',
        fromInventory = origin and origin.fromInventory or (isProjectInvoker and invoker or 'system'),
        toType = toType,
        toInventory = toInventory,
        item = itemName,
        count = payload.count,
        metadata = payload.metadata
    }

    if origin and origin.extra then
        entry.extra = origin.extra
    elseif isProjectInvoker then
        entry.extra = { invoker = invoker }
    end

    appendLogLine(buildLtsv(entry))
end)
