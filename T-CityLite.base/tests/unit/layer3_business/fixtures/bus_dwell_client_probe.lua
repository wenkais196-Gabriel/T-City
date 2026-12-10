-- bus_dwell_client_probe.lua — 站内自动识别：客户端「不上报」+ 停稳 HUD 状态机。
--
-- 全部现场加载真实源码（不复制实现）：
--   1. client/quest_logistics_client.lua 的 [node-validator] 块
--      * auto_advance=true → 不建交互线程、不显示「按 E」、不上报；
--      * 关掉 auto_advance（正向对照）→ 建线程，按一次 E 上报一次 nodeComplete。
--   2. client/quest_bus_client.lua 的 [bus-dwell-hud] 块
--      * dwell_s 归零 / 不在站内 → 文案回到「停稳计时」；
--      * 失败文案 3 s 后自动消失；
--      * bus_arrived 立即清掉失败提示；
--      * 迟到的上一站 bus_arrived 不会清掉下一站。
--
-- 用法: lua5.4 bus_dwell_client_probe.lua <custom-quest 资源目录>

local here = (arg[0] or ''):match('^(.*)[/\\][^/\\]*$') or '.'
local lib = dofile(here .. '/probe_lib.lua')

local RES = assert(arg[1], '用法: lua5.4 bus_dwell_client_probe.lua <custom-quest资源目录>')

local results = {}
local function check(name, ok, detail) lib.check(results, name, ok, detail) end

-- ---------------------------------------------------------------------------
-- 1. 真实 nodeValidator 处理器：auto_advance 时客户端不许上报
-- ---------------------------------------------------------------------------
local logisticsSource = lib.load_source(RES .. '/client/quest_logistics_client.lua')
local validatorBlock = lib.extract_block(logisticsSource, 'node-validator')

local nodeHandler = nil
local threads = {}
local sentEvents = {}
local notifications = {}
local blips = {}

local env = {}
env.activeNode = nil
env.ClearZone = function() env.activeNode = nil end
env.SetNewBlip = function(coords) blips[#blips + 1] = coords end
env.vector3 = lib.vector3
env.QBCore = {
    Functions = {
        Notify = function(text, kind)
            notifications[#notifications + 1] = { text = tostring(text), kind = kind }
        end,
    },
}
env.Citizen = {
    CreateThread = function(fn) threads[#threads + 1] = fn end,
    Wait = function() end,
}
env.PlayerPedId = function() return 1 end
env.GetEntityCoords = function() return lib.vector3(1.0, 2.0, 3.0) end
env.IsControlJustPressed = function() return true end
env.GetGameTimer = function() return 1000 end
env.GetVehiclePedIsIn = function() return 1 end
env.NetworkGetNetworkIdFromEntity = function() return 42 end
env.exports = {}
env.TriggerServerEvent = function(name, ...)
    sentEvents[#sentEvents + 1] = { name = name, args = { ... } }
end
env.PolyZone = nil
env.RegisterNetEvent = function(name, fn)
    if name == 'quest:client:nodeValidator' then nodeHandler = fn end
end

assert(load(validatorBlock, '@node-validator-block', 't', env))()
assert(type(nodeHandler) == 'function', 'nodeValidator 处理器没有注册')

local function stopData(stepId, extra)
    local data = {
        questId = 'bus_v1_city',
        stepId = stepId,
        coords = { x = 1.0, y = 2.0, z = 3.0 },
        radius = 10.0,
        label = 'Textile City 站台',
        in_vehicle = true,
    }
    for key, value in pairs(extra or {}) do data[key] = value end
    return data
end

nodeHandler(stopData('step_stop_01', { auto_advance = true }))
-- 若防护被删掉，线程会被建出来：同步跑完所有已建线程（模拟客户端 tick），
-- 这样「不上报」不是靠线程没跑，而是靠真的没有上报。
for _, thread in ipairs(threads) do thread() end
check('AUTO_ADVANCE_NO_INTERACT_THREAD', #threads == 0,
    ('threads=%d'):format(#threads))
check('AUTO_ADVANCE_NO_PRESS_PROMPT', #notifications == 0,
    ('notifies=%d first=%s'):format(#notifications,
        notifications[1] and notifications[1].text or 'nil'))
check('AUTO_ADVANCE_NO_REPORT', #sentEvents == 0,
    ('events=%d'):format(#sentEvents))
check('AUTO_ADVANCE_KEEPS_BLIP', #blips == 1,
    ('blips=%d'):format(#blips))

-- 正向对照清场：关掉 auto_advance 时，同一处理器仍会建交互线程；
-- 同步跑一拍（模拟按 E）→ 只上报一次，且上报后立刻清 activeNode 退出。
threads, notifications, sentEvents = {}, {}, {}
env.activeNode = nil
nodeHandler(stopData('step_stop_01'))
check('MANUAL_STOP_STARTS_INTERACT_THREAD', #threads == 1,
    ('threads=%d'):format(#threads))
if threads[1] then threads[1]() end
check('MANUAL_STOP_REPORTS_ONCE_ON_E',
    #sentEvents == 1
        and sentEvents[1].name == 'quest:server:nodeComplete'
        and sentEvents[1].args[1] == 'bus_v1_city'
        and sentEvents[1].args[2] == 'step_stop_01'
        and env.activeNode == nil,
    ('events=%d name=%s step=%s activeNode=%s'):format(#sentEvents,
        sentEvents[1] and tostring(sentEvents[1].name) or 'nil',
        sentEvents[1] and tostring(sentEvents[1].args[2]) or 'nil',
        tostring(env.activeNode)))

-- ---------------------------------------------------------------------------
-- 2. 真实 [bus-dwell-hud]：进度归零 / 失败 3 s 自动清除 / 到站立即清除
-- ---------------------------------------------------------------------------
local busSource = lib.load_source(RES .. '/client/quest_bus_client.lua')
local H = lib.load_block(busSource, 'bus-dwell-hud', {
    'BusDwellNew', 'BusDwellStation', 'BusDwellNode', 'BusDwellSample',
    'BusDwellArrived', 'BusDwellFailure', 'BusDwellTick', 'BusDwellPrefix',
    'BusDwellView',
})

local hud = H.BusDwellNew(0)
H.BusDwellNode(hud, {
    questId = 'bus_v1_city', stepId = 'step_stop_01',
    line = '南环', index = 3, index_total = 10, label = 'Mission Row',
    validator_data = { dwell_sec = 3.0 },
}, 0)
local waiting = H.BusDwellView(hud, 0)
check('HUD_WAITING_TEXT',
    waiting.kind == 'waiting' and waiting.text:find('停稳计时', 1, true) ~= nil
        and waiting.text:find('0/3', 1, true) ~= nil,
    ('kind=%s text=%s'):format(waiting.kind, waiting.text))
check('HUD_LINE_AND_STOP_TEXT',
    waiting.text:find('线=南环', 1, true) ~= nil
        and waiting.text:find('站 3/10', 1, true) ~= nil
        and waiting.text:find('Mission Row', 1, true) ~= nil,
    ('text=%s'):format(waiting.text))

H.BusDwellSample(hud, {
    stepId = 'step_stop_01', dwell_s = 1.2, dwell_sec = 3.0, in_zone = true,
}, 500)
local dwelling = H.BusDwellView(hud, 500)
check('HUD_DWELL_PROGRESS',
    dwelling.kind == 'dwelling'
        and dwelling.text:find('自动发车', 1, true) ~= nil
        and dwelling.text:find('1/3', 1, true) ~= nil,
    ('kind=%s text=%s'):format(dwelling.kind, dwelling.text))

H.BusDwellSample(hud, {
    stepId = 'step_stop_01', dwell_s = 0, dwell_sec = 3.0, in_zone = false,
}, 1000)
local reset = H.BusDwellView(hud, 1000)
check('HUD_RESET_TO_DWELL_TIMER',
    reset.kind == 'waiting' and reset.text:find('停稳计时', 1, true) ~= nil,
    ('kind=%s text=%s'):format(reset.kind, reset.text))

H.BusDwellSample(hud, {
    stepId = 'step_stop_01', dwell_s = 0.5, dwell_sec = 3.0, in_zone = true,
}, 1100)
H.BusDwellFailure(hud, {
    text = '还没停稳 3 秒（或车速过快）', duration_ms = 3000,
}, 2000)
local failed = H.BusDwellView(hud, 2000)
check('HUD_FAILURE_TEXT_IS_HUMAN',
    failed.kind == 'error' and failed.text:find('还没停稳', 1, true) ~= nil,
    ('kind=%s text=%s'):format(failed.kind, failed.text))
local stillFailed = H.BusDwellView(hud, 4999)
check('HUD_FAILURE_STILL_VISIBLE_BEFORE_3S', stillFailed.kind == 'error',
    ('kind=%s'):format(stillFailed.kind))
local expired = H.BusDwellView(hud, 5000)
check('HUD_FAILURE_AUTO_CLEARS_AT_3S',
    expired.kind ~= 'error' and expired.kind == 'dwelling',
    ('kind=%s text=%s'):format(expired.kind, expired.text))

H.BusDwellFailure(hud, {
    text = '还没停稳 3 秒（或车速过快）', duration_ms = 3000,
}, 6000)
H.BusDwellArrived(hud, { stepId = 'step_stop_01' }, 6500)
local arrived = H.BusDwellView(hud, 6500)
check('HUD_ARRIVED_CLEARS_FAILURE_IMMEDIATELY', arrived.kind == 'hidden',
    ('kind=%s text=%s'):format(arrived.kind, arrived.text))

-- 迟到的上一站 bus_arrived 不能把下一站已经显示的失败提示清掉。
local hudNext = H.BusDwellNew(0)
H.BusDwellNode(hudNext, { questId = 'bus_v1_city', stepId = 'step_stop_02' }, 0)
H.BusDwellFailure(hudNext, { text = '还没停稳 3 秒（或车速过快）', duration_ms = 3000 }, 100)
H.BusDwellArrived(hudNext, { stepId = 'step_stop_01' }, 200)
local lateArrived = H.BusDwellView(hudNext, 200)
check('HUD_LATE_ARRIVED_KEEPS_NEXT_STOP_HINT', lateArrived.kind == 'error',
    ('kind=%s text=%s'):format(lateArrived.kind, lateArrived.text))

lib.emit(results)
