-- tests/unit/layer3_business/fixtures/garages_probe.lua
-- 真加载 qb-garages 的 config.lua + server/main.lua，直接调用服务端回调/事件：
--   1) spawnvehicle：别人的车牌 / 车型不符 / 生成点太远 → 必须拒绝；正常 → 放行
--   2) syncGarage：非管理员不能覆盖全服车库配置
--   3) PayDepotPrice：不是自己的车 / 车没被扣押 → 不能取车

local RES = arg[1] or error('need resource dir')

local OUT = {}
local function emit(...)
    local parts = {}
    for index = 1, select('#', ...) do parts[index] = tostring(select(index, ...)) end
    OUT[#OUT + 1] = table.concat(parts, '|')
end

local state = {
  coords = nil,
  spawned = {},
  garageTable = nil,
  dbRows = {},          -- plate → { citizenid, vehicle, state, depotprice, mods }
  permission = false,   -- HasPermission 返回
  -- houselocations 表：garage 列是 json 字符串（qb-houses 写入的房车点位）
  houses = { { name = 'house1', garage = '{"x":10.0,"y":20.0,"z":30.0,"w":0.0}' } },
}

local player = {
  PlayerData = {
    source = 1,
    citizenid = 'TESTCID',
    license = 'LIC',
    metadata = { licences = {} },
    money = { cash = 10000, bank = 10000 },
    charinfo = { firstname = 'T', lastname = 'C' },
  },
  Functions = {
    RemoveMoney = function() return true end,
    GetItemByName = function() return nil end,
  },
}

local QBCoreMock = {
  Functions = {
    GetPlayer = function(source) return source == 1 and player or nil end,
    GetPlayerByCitizenId = function() return player end,
    HasPermission = function() return state.permission end,
    CreateCallback = function(name, fn) state.callbacks = state.callbacks or {}; state.callbacks[name] = fn end,
    GetDutyCount = function() return 0 end,
  },
  Shared = {
    -- category 必须与 server/main.lua 的 vehicleClasses 键一致（sedans/helicopters），
    -- 否则 S4b 的执照门禁根本不会被走到。
    Vehicles = setmetatable({}, { __index = function(_, model)
      if model == 'helicopter' then return { category = 'helicopters', type = 'heli' } end
      return { category = 'sedans', type = 'automobile' }
    end }),
    Items = setmetatable({}, { __index = function(_, k) return { label = tostring(k) } end }),
  },
  Commands = { Add = function() end },
}

local handlers = {}
RegisterNetEvent = function(name, fn) handlers[name] = fn end
RegisterServerEvent = RegisterNetEvent
AddEventHandler = function(name, fn) handlers[name] = fn end
TriggerClientEvent = function() end
TriggerEvent = function() end
CreateThread = function() end
SetTimeout = function() end
Wait = function() end
GetGameTimer = function() return 0 end
GetConvar = function(_, default) return default end
Lang = { t = function(a, b) local key = type(a) == 'string' and a or b; return tostring(key) end }
-- 只解析测试里用到的扁平形状：{"x":1.0,"y":2.0,"z":3.0,"w":0.0}
json = {
  encode = function() return '{}' end,
  decode = function(text)
    local out = {}
    for key, value in tostring(text):gmatch('"([%w_]+)"%s*:%s*([%-%d%.]+)') do
      out[key] = tonumber(value)
    end
    return out
  end,
}
vector2 = function(x, y) return { x = x, y = y } end
local vectorMeta = {}
vectorMeta.__sub = function(a, b)
  return setmetatable({ x = (a.x or 0) - (b.x or 0), y = (a.y or 0) - (b.y or 0), z = (a.z or 0) - (b.z or 0) }, vectorMeta)
end
vectorMeta.__len = function(a) return math.sqrt((a.x or 0) ^ 2 + (a.y or 0) ^ 2 + (a.z or 0) ^ 2) end
local function vec3(x, y, z) return setmetatable({ x = x or 0, y = y or 0, z = z or 0 }, vectorMeta) end
vector3 = vec3
vector4 = function(x, y, z, w)
  local value = vec3(x, y, z)
  value.w = w
  value.xyz = vec3(x, y, z)
  return value
end

GetPlayerPed = function() return 1 end
GetEntityCoords = function() return state.coords or vec3(0, 0, 0) end
CreateVehicleServerSetter = function(model)
  state.spawned[#state.spawned + 1] = model
  return 1000 + #state.spawned
end
NetworkGetNetworkIdFromEntity = function(entity) return 500 + (entity or 0) end
NetworkGetEntityFromNetworkId = function(netId) return netId end
DoesEntityExist = function(entity) return entity ~= nil and entity ~= 0 end
SetVehicleNumberPlateText = function() end

local function rowFor(plate)
  local row = state.dbRows[plate]
  if not row then return nil end
  return { citizenid = row.citizenid, vehicle = row.vehicle, state = row.state, depotprice = row.depotprice, mods = row.mods }
end

MySQL = {
  single = { await = function(_, params) return rowFor(params and params[1]) end },
  scalar = {
    await = function(sql, params)
      if type(sql) == 'string' and sql:find('COUNT', 1, true) then return 0 end
      local row = rowFor(params and params[1])
      if not row then return nil end
      if sql:find('depotprice', 1, true) then return row.depotprice end
      return row.citizenid
    end,
  },
  query = {
    await = function(sql)
      if type(sql) == 'string' and sql:find('houselocations', 1, true) then return state.houses end
      return {}
    end,
  },
  update = function() return 1 end,
  insert = function() return 1 end,
}

exports = setmetatable({}, {
  __call = function(_, name, fn) rawset(exports, name, fn) end,
  __index = function(_, name)
    if name == 'qb-core' then return { GetCoreObject = function() return QBCoreMock end } end
    if name == 'qb-houses' then return { hasKey = function() return true end } end
    return setmetatable({}, { __index = function() return function() return true end end })
  end,
})

local function load_lua(path, chunkname)
  local handle = assert(io.open(path, 'r'))
  local source = handle:read('a')
  handle:close()
  source = source:gsub('`([A-Z][A-Z0-9_]*)`', "GetHashKey('%1')")
  assert(load(source, '@' .. chunkname))()
end
GetHashKey = function(value) return 'hash:' .. tostring(value) end

load_lua(RES .. '/config.lua', 'config.lua')
load_lua(RES .. '/server/main.lua', 'main.lua')

local function fireAs(src, name, ...)
  _G.source = src
  local handler = handlers[name]
  if not handler then error('handler 未注册: ' .. name) end
  local ok, err = pcall(handler, ...)
  _G.source = nil
  if not ok then OUT[#OUT + 1] = 'HANDLER_ERROR|' .. tostring(err) end
  return ok
end

local function callCallback(name, src, ...)
  local fn = state.callbacks and state.callbacks[name]
  if not fn then error('callback 未注册: ' .. name) end
  local result = nil
  local packed = nil
  local function cb(...) packed = { ... } end
  local ok, err = pcall(fn, src, cb, ...)
  if not ok then OUT[#OUT + 1] = 'HANDLER_ERROR|' .. tostring(err) end
  return packed
end

state.coords = vec3(0.0, 0.0, 0.0)
state.dbRows['MINE'] = { citizenid = 'TESTCID', vehicle = 'adder', state = 1, depotprice = 0, mods = '{}' }
state.dbRows['OTHERS'] = { citizenid = 'OTHER', vehicle = 'adder', state = 1, depotprice = 0, mods = '{}' }
state.dbRows['IMPOUNDED'] = { citizenid = 'TESTCID', vehicle = 'adder', state = 2, depotprice = 500, mods = '{}' }
-- AutoRespawn = false 时 onResourceStart 给"在外"车辆标价（state 仍是 0）→ 也必须能赎
state.dbRows['PRICEONLY'] = { citizenid = 'TESTCID', vehicle = 'adder', state = 0, depotprice = 500, mods = '{}' }

-- ── 1. spawnvehicle：自己的车 / 正常坐标 → 放行 ──
emit('SCENARIO', 'spawn-own')
local out = callCallback('qb-garages:server:spawnvehicle', 1, 'MINE', 'adder', { x = 0.0, y = 0.0, z = 0.0, w = 0.0 })
emit('SPAWN_OK', tostring(out ~= nil and out[1] ~= nil))

-- ── 2. 别人的车牌 → 拒绝 ──
emit('SCENARIO', 'spawn-others-plate')
out = callCallback('qb-garages:server:spawnvehicle', 1, 'OTHERS', 'adder', { x = 0.0, y = 0.0, z = 0.0, w = 0.0 })
emit('SPAWN_OTHERS', tostring(out == nil or out[1] == nil))

-- ── 3. 车型不符（拿自己的车牌生成别的模型） → 拒绝 ──
emit('SCENARIO', 'spawn-model-mismatch')
out = callCallback('qb-garages:server:spawnvehicle', 1, 'MINE', 'jet', { x = 0.0, y = 0.0, z = 0.0, w = 0.0 })
emit('SPAWN_MISMATCH', tostring(out == nil or out[1] == nil))

-- ── 4. 生成点 5000 米外 → 拒绝 ──
emit('SCENARIO', 'spawn-far')
out = callCallback('qb-garages:server:spawnvehicle', 1, 'MINE', 'adder', { x = 5000.0, y = 5000.0, z = 0.0, w = 0.0 })
emit('SPAWN_FAR', tostring(out == nil or out[1] == nil))

-- ── 4b. 坐标必须是 table / vector3 / vector4，且带 x/y/z ──
emit('SCENARIO', 'spawn-bad-coords')
out = callCallback('qb-garages:server:spawnvehicle', 1, 'MINE', 'adder', 'not-a-position')
emit('SPAWN_BAD_COORDS', tostring(out == nil or out[1] == nil))
out = callCallback('qb-garages:server:spawnvehicle', 1, 'MINE', 'adder', { x = 0.0, y = 0.0 })
emit('SPAWN_MISSING_Z', tostring(out == nil or out[1] == nil))

-- ── 5. syncGarage：非管理员不能覆盖配置 ──
emit('SCENARIO', 'sync-garage')
local before = Config.Garages
fireAs(1, 'qb-garages:server:syncGarage', { hacked = true })
emit('SYNC_BLOCKED_FOR_PLAYER', tostring(Config.Garages ~= nil and Config.Garages.hacked == nil))
local houseEntry = {
  houseName = 'house1', label = 'House One', type = 'house',
  spawnPoint = { vec3(10.0, 20.0, 30.0) },   -- 与 houselocations.garage 同点
}
-- 塞一个离房子 5 公里的"车库点"：服务端必须拒绝（否则等于任意坐标刷车）
local teleportEntry = {
  houseName = 'house1', label = 'Teleport', type = 'house',
  spawnPoint = { vec3(5000.0, 5000.0, 30.0) },
}
state.permission = false
fireAs(1, 'qb-garages:server:syncGarage', {
  hacked = { label = 'pwned', type = 'public' },
  housekey = houseEntry,
  -- 用公共车库的名字当 key，企图顶掉非房车条目
  motelgarage = houseEntry,
  teleportkey = teleportEntry,
  [ 'foreign' ] = { houseName = 'not-my-house', label = 'X', type = 'house', spawnPoint = { vec3(1, 2, 3) } },
})
emit('SYNC_PUBLIC_UNTOUCHED', tostring(Config.Garages.hacked == nil))
emit('SYNC_HOUSE_MERGED', tostring(Config.Garages.housekey ~= nil and Config.Garages.housekey.houseName == 'house1'))
emit('SYNC_FOREIGN_HOUSE_REJECTED', tostring(Config.Garages['foreign'] == nil))
emit('SYNC_FAR_HOUSE_POINT_REJECTED', tostring(Config.Garages.teleportkey == nil))
emit('SYNC_PUBLIC_KEY_NOT_HIJACKED',
     tostring(Config.Garages.motelgarage ~= nil and Config.Garages.motelgarage.type == 'public'))
state.permission = true
fireAs(1, 'qb-garages:server:syncGarage', { hacked = true })
emit('SYNC_ALLOWED_FOR_ADMIN', tostring(Config.Garages ~= nil and Config.Garages.hacked == true))
Config.Garages = before

-- ── 6. PayDepotPrice：别人的车 / 未扣押 → 不取车 ──
emit('SCENARIO', 'depot')
local taken = 0
local originalTrigger = TriggerClientEvent
TriggerClientEvent = function(name)
  if name == 'qb-garages:client:takeOutGarage' then taken = taken + 1 end
end
fireAs(1, 'qb-garages:server:PayDepotPrice', { plate = 'OTHERS' })
emit('DEPOT_OTHERS', tostring(taken == 0))
fireAs(1, 'qb-garages:server:PayDepotPrice', { plate = 'MINE' })
emit('DEPOT_NOT_IMPOUNDED', tostring(taken == 0))
fireAs(1, 'qb-garages:server:PayDepotPrice', { plate = 'IMPOUNDED' })
emit('DEPOT_IMPOUNDED', tostring(taken == 1))
TriggerClientEvent = originalTrigger

-- ── 7. UpdateOutsideVehicle：登记 / 清空 / 别人的车牌 ──
emit('SCENARIO', 'outside')
local outsideHandler = handlers['qb-garages:server:UpdateOutsideVehicle']
local function outsideTable()
  for index = 1, 60 do
    local name, value = debug.getupvalue(outsideHandler, index)
    if not name then break end
    if name == 'OutsideVehicles' then return value end
  end
  return nil
end

fireAs(1, 'qb-garages:server:UpdateOutsideVehicle', 'MINE', 777)
emit('OUTSIDE_SET', tostring(outsideTable()['MINE'] ~= nil))
-- 存车时客户端传 nil：必须清掉，否则 IsSpawnOk 永远认为车在外面（存了就取不出来）
fireAs(1, 'qb-garages:server:UpdateOutsideVehicle', 'MINE', nil)
emit('OUTSIDE_CLEARED', tostring(outsideTable()['MINE'] == nil))
fireAs(1, 'qb-garages:server:UpdateOutsideVehicle', 'OTHERS', 778)
emit('OUTSIDE_OTHERS_BLOCKED', tostring(outsideTable()['OTHERS'] == nil))

-- ── 8. 只有 depotprice、state=0 的车也能赎（AutoRespawn=false 的口径） ──
emit('SCENARIO', 'depot-price-only')
taken = 0
TriggerClientEvent = function(name)
  if name == 'qb-garages:client:takeOutGarage' then taken = taken + 1 end
end
fireAs(1, 'qb-garages:server:PayDepotPrice', { plate = 'PRICEONLY' })
emit('DEPOT_PRICE_ONLY', tostring(taken == 1))
TriggerClientEvent = originalTrigger

-- ── 9. S4b 资质门禁：地面软执法 / 航空硬拦 ──
emit('SCENARIO', 'qualification-gates')
state.dbRows['HELI'] = { citizenid = 'TESTCID', vehicle = 'helicopter', state = 1, depotprice = 0, mods = '{}' }

local function setMetadata(metadata)
  player.PlayerData.metadata = metadata or {}
end

local function spawnAllowed(plate, model)
  state.spawned = {}
  local packed = callCallback('qb-garages:server:spawnvehicle', 1, plate, model,
    { x = 0.0, y = 0.0, z = 0.0, w = 0.0 })
  return packed ~= nil and packed[1] ~= nil
end

-- 新角色：driver=unclaimed 仍可开地面载具（Q1-A / Q3-A 软执法）
setMetadata({ identity = { quals = { ['drive.light'] = { status = 'unclaimed' } } } })
emit('SPAWN_DRIVER_UNCLAIMED_ALLOWED', tostring(spawnAllowed('MINE', 'adder')))

-- suspended / revoked / expired 硬拦
setMetadata({ identity = { quals = { ['drive.light'] = { status = 'suspended' } } } })
emit('SPAWN_DRIVER_SUSPENDED_BLOCKED', tostring(not spawnAllowed('MINE', 'adder')))
setMetadata({ identity = { quals = { ['drive.light'] = { status = 'revoked' } } } })
emit('SPAWN_DRIVER_REVOKED_BLOCKED', tostring(not spawnAllowed('MINE', 'adder')))
setMetadata({ identity = { quals = { ['drive.light'] = { status = 'expired' } } } })
emit('SPAWN_DRIVER_EXPIRED_BLOCKED', tostring(not spawnAllowed('MINE', 'adder')))

-- 航空硬拦：unclaimed 拒绝，active（固定翼或旋翼）放行
setMetadata({ identity = { quals = { ['air.fixed'] = { status = 'unclaimed' } } } })
emit('SPAWN_PILOT_UNCLAIMED_BLOCKED', tostring(not spawnAllowed('HELI', 'helicopter')))
setMetadata({ identity = { quals = { ['air.fixed'] = { status = 'active' } } } })
emit('SPAWN_PILOT_ACTIVE_ALLOWED', tostring(spawnAllowed('HELI', 'helicopter')))
setMetadata({ identity = { quals = { ['air.rotary'] = { status = 'active' } } } })
emit('SPAWN_ROTARY_ACTIVE_ALLOWED', tostring(spawnAllowed('HELI', 'helicopter')))

-- 无 identity 投影时回退 legacy：held 放行、suspended 拒绝
setMetadata({ licences = { pilot = true }, cert_status = { pilot = 'held' } })
emit('SPAWN_PILOT_LEGACY_HELD_ALLOWED', tostring(spawnAllowed('HELI', 'helicopter')))
setMetadata({ licences = { driver = true }, cert_status = { driver = 'suspended' } })
emit('SPAWN_DRIVER_LEGACY_SUSPENDED_BLOCKED', tostring(not spawnAllowed('MINE', 'adder')))

emit('SCENARIO', 'done')
io.write(table.concat(OUT, '\n'), '\n')
