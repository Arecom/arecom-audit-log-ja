--------------------------------------------------------------------------------
-- arecom-audit-log: インベントリ操作ログ収集スクリプト
--------------------------------------------------------------------------------
-- このスクリプトは以下のソースからログを収集します:
--
-- 【ox_inventory】
--   - swapItems  : アイテムの移動・交換（インベントリ間移動、ドロップ等）
--   - buyItem    : ショップでのアイテム購入
--   - craftItem  : クラフトベンチでのアイテム作成
--   - createItem : アイテムのインベントリ追加（上記含む全てのアイテム生成）
--
-- 【外部スクリプト】
--   - exports.ox_inventory:AddItem() を呼び出すプロジェクト内スクリプト
--   - createItemフック内でGetInvokingResource()により呼び出し元を特定
--   - ログのextra.invokerフィールドに呼び出し元スクリプト名を記録
--
-- ログフォーマット: LTSV (Labeled Tab-Separated Values)
-- 出力先: logs/inventory_YYYY-MM-DD.log
--------------------------------------------------------------------------------

local RESOURCE_NAME = GetCurrentResourceName()
local META_KEYS = { 'serial', 'durability', 'quality' }
local Config = Config or {}
Config.Debug = Config.Debug == true
Config.OriginTtlMs = tonumber(Config.OriginTtlMs) or 15000

local resourcePresenceCache = {}  -- リソース存在チェックのキャッシュ
local pendingOrigins = {}         -- buyItem/craftItem の origin情報一時保存

--------------------------------------------------------------------------------
-- ユーティリティ関数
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

-- 指定されたリソース名がプロジェクト内に存在するかチェック
-- 外部リソース（ox_inventory以外の非プロジェクトスクリプト）からの
-- アイテム追加を除外するために使用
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
-- LTSV形式ログ構築
-- フィールド: time, action, id, discord, citid, from, →to, item, count, extra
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
-- Origin管理関数
-- ox_inventoryのbuyItem/craftItemフックでは、アイテムが実際に追加される前に
-- 呼ばれるため、origin情報を一時保存し、createItemフックで取得する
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
-- ox_inventory フック登録
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- [ログソース: ox_inventory] swapItemsフック
-- 発火条件: プレイヤーがインベントリ間でアイテムを移動・交換した時
-- 対象操作:
--   - プレイヤーインベントリ間の移動
--   - ストレージ（トランク、グローブボックス、スタッシュ等）への移動
--   - ドロップアイテムの拾得/設置
--   - 他プレイヤーへのアイテム受け渡し
--------------------------------------------------------------------------------
exports.ox_inventory:registerHook('swapItems', function(payload)
    appendLogLine(buildLtsv(payload))
    return true
end)

--------------------------------------------------------------------------------
-- [ログソース: ox_inventory] buyItemフック
-- 発火条件: プレイヤーがショップでアイテムを購入した時
-- 対象操作:
--   - ox_inventoryのショップシステムからの購入
--   - 通貨: money, bank, black_money等
-- 備考: このフックは購入確定前に呼ばれるため、origin情報を保存し
--       後続のcreateItemフックで実際のログ出力を行う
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
-- [ログソース: ox_inventory] craftItemフック
-- 発火条件: プレイヤーがクラフトベンチでアイテムをクラフトした時
-- 対象操作:
--   - ox_inventoryのクラフトシステムからのアイテム作成
-- 備考: このフックはクラフト確定前に呼ばれるため、origin情報を保存し
--       後続のcreateItemフックで実際のログ出力を行う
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
-- [ログソース: ox_inventory + 外部スクリプト] createItemフック
-- 発火条件: アイテムがインベントリに追加された時
-- 対象操作:
--   - ox_inventory内部でのアイテム生成（buyItem/craftItemの結果）
--   - 外部スクリプトからの exports.ox_inventory:AddItem() 呼び出し
--
-- ログ出力対象:
--   1. buyItem/craftItemフック経由のアイテム追加（origin情報あり）
--   2. プロジェクト内スクリプトからのアイテム追加（invokerがリソースとして存在）
--
-- 除外対象:
--   - ox_inventory以外の外部リソースからの直接呼び出し
--     （isProjectResource() でプロジェクト内スクリプトか判定）
--
-- 呼び出し元スクリプトの特定:
--   GetInvokingResource() で呼び出し元リソース名を取得し、
--   extraフィールドのinvokerとしてログに記録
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
