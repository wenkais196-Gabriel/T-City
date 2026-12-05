-- ==============================================================
-- quest_hotdog_vendor_client.lua — 热狗摊 S4 客户端（卖：NPC 报价 / 玩家购买）
-- ==============================================================
-- 职责（只做表现与转发，不做裁决）：
--   1. 摊主：摊位 3 m 内画状态条，按 E 请求开卖/收摊（本地事件交给接线方）
--   2. 摊主：收到 vendorOffer 后画右下报价面板 + 顾客头顶 3D 提示，Y/N 转发
--   3. 玩家：别人摊位 2.5 m 内按 ALT 打开购买菜单，Enter 只发 purchase 请求
--   4. 清理：打烊 / 任务结束 / 资源停止，清面板、菜单、顾客 ped
--
-- 权威边界（为什么客户端只“转发”）：
--   * 价格、库存、能不能买全部由 server/quest_vendor.lua 决定；本文件用
--     vendorState 的数字只做显示。按下 Enter 时不带金额、不带库存判断结果，
--     也不把本地禁用当成权限（面板隐藏 ≠ 授权）。
--   * 客户端 → 服务端的动作全部走 quest:server:vendorAction
--     （accept / reject / purchase / cook / close）；服务端按 offerId / boothNetId
--     反查会话后再裁决。本文件不自己算价格、库存或成交结果。
--
-- 事件契约（只接收两条下行事件）：
--   quest:client:vendorState { questId, boothNetId, coords, state, stock, raw,
--                              prices, sold, revenue }
--   quest:client:vendorOffer { questId, offerId, boothNetId, item, count, price,
--                              expiresAt, remainingMs, inboundMs, patienceMs }
--
-- 键位（RegisterKeyMapping，玩家可在游戏设置里改）：
--   E = 摊主开卖/收摊；G = 做热狗；Y = 成交；N = 拒绝；ALT = 玩家购买菜单。
--   面板可见时 RegisterKeyMapping 可能因 NUI 焦点不再派发，主循环另有
--   IsRawKeyDown 边沿轮询兜底（见 [quest-hotdog-vendor-keys] 标记块）。
--   ⚠️ 与 UX 规格 §5.1 的差异：规格用 G 开卖/打烊、ALT 走 qb-target；
--      本片按任务书用 E / ALT。ALT 会同时触发 qb-target（它默认也绑 LMENU），
--      真机如果两套 UI 打架，应改成 qb-target 的一个选项或换键。
--
-- 买家侧（A10 已接线）：
--   vendorState 现在有两种 payload：摊主单播（缺省 isOwner=true）与摊位附近的
--   旁观者广播（显式 isOwner=false，只含 boothNetId/state/coords/items）。
--   IsOwnPayload 以 isOwner 为准；旁观者记录在离开 PUBLIC_CLEAR_DISTANCE 后清掉，
--   否则服务端停止广播（不在半径内）时客户端会一直留着一个过期的“别人的摊”。
-- ==============================================================

local QBCore = nil
do
    local ok, core = pcall(function() return exports['qb-core']:GetCoreObject() end)
    if ok then QBCore = core end
end

-- CEF 焦点：native 调用全部在 client/vendor_focus.lua（清单里排在本文件之前）。
-- 本文件只登记/释放 owner，绝不直接调 SetNuiFocus。
local Focus = VendorFocus
if type(Focus) ~= 'table' then
    -- 只有 fxmanifest 顺序被改坏才会走到这里：按钮点不了，但键盘路径仍然可用。
    Focus = {
        Acquire = function() end,
        ReleaseOwner = function() end,
        ReleaseAll = function() end,
        IsActive = function() return false end,
    }
end

-- ==============================================================
-- 常量
-- ==============================================================

-- 原生控制号（与 UX §5.1 保持一致：不新造控制，只做前台菜单导航）
local CONTROL_FRONTEND_UP      = 172
local CONTROL_FRONTEND_DOWN    = 173
local CONTROL_FRONTEND_ACCEPT  = 176
local CONTROL_FRONTEND_CANCEL  = 177
local CONTROL_FRONTEND_CANCEL2 = 202

local OWNER_DISTANCE = 3.0      -- 摊主状态条 / 开卖收摊
local BUYER_DISTANCE = 2.5      -- 玩家购买菜单
local KEY_POLL_DISTANCE = 3.0   -- #490：距任一摊位这么近就轮询原始按键（E/G）
local PUBLIC_CLEAR_DISTANCE = 12.0  -- 超过它就不再收到广播，清掉旁观者记录（服务端半径 10 m + 2 m 余量）
local PENDING_MS     = 3000     -- 发出开卖/收摊请求后等新 vendorState 的窗口
local BUY_DEBOUNCE_MS = 1500    -- 本地防连点；真正的频率闸在服务端
local WAIT_IDLE      = 500      -- 没有任何摊位时
local WAIT_FAR       = 150      -- 有摊位但玩家不在范围内
local WAIT_NEAR      = 0        -- 玩家在范围内 / 报价 / 菜单
local WAIT_DEPART    = 250      -- 有顾客在离场：走位是 native 任务，250 ms 够用

-- 服务端时间戳与客户端 GetGameTimer 不同源时的兜底耐心。
-- 45s 是 server/quest_vendor.lua 的默认 patience_ms；只有在接线方既没给
-- remainingMs、expiresAt 又明显不是本机时钟时才会用到（见 vendorOffer 处理）。
local FALLBACK_PATIENCE_MS = 45000
local MAX_PLAUSIBLE_MS     = 180000   -- 超过 3 分钟的“剩余时间”一定不是耐心

local QUALITY_LABELS = {
    common = '普通',
    rare   = '稀有',
    exotic = '异域',
}

local QUALITY_LABELS_LONG = {
    common = '普通热狗',
    rare   = '稀有热狗',
    exotic = '异域热狗',
}

-- 符号是颜色的替代信息载体（UX A16）：看不清颜色也能分辨档位
local QUALITY_SYMBOLS = {
    common = '●',
    rare   = '◆',
    exotic = '★',
}

-- 菜单按任务书的顺序：普通 → 稀有 → 异域
local MENU_ORDER = { 'common', 'rare', 'exotic' }

local COLOR = {
    white = { 255, 255, 255, 235 },
    grey  = { 150, 150, 150, 200 },
    gold  = { 255, 205, 90, 255 },
    green = { 90, 220, 120, 255 },
    red   = { 235, 85, 85, 255 },
    amber = { 240, 175, 70, 255 },
}

-- ==============================================================
-- 本地状态（不要提升成全局！）
-- ==============================================================

local Booths = {}          -- [boothNetId] = booth 记录
local ActiveOffer = nil    -- 当前报价（同一时刻只显示一个）
local BuyMenu = nil        -- 购买菜单
local ResolvedOffers = {}  -- 已按过 Y/N 的 offerId，防止重复事件把面板弹回来
local DepartingCustomers = {} -- [ped] = 离场记录；不挂在 ActiveOffer 上，不占进店名额

-- ==============================================================
-- 小工具
-- ==============================================================

local function NumberOr(value, default)
    local number = tonumber(value)
    if not number or number ~= number then return default or 0 end
    return number
end

--- FiveM 的 BOOL native 有时返回 1/0 而不是 true/false。
--- Lua 里 0 是 truthy，直接 if DoesEntityExist(...) 会把“不存在”当成“存在”。
local function NativeBool(value)
    return value == true or value == 1
end

--- 金额只用于显示；服务端才是唯一计价方。
local function Money(value)
    if type(QuestMoney) == 'function' then
        return QuestMoney(value)
    end
    local number = NumberOr(value, 0)
    if number % 1 == 0 then
        return ('%d'):format(number)
    end
    return ('%.2f'):format(number)
end

--- 同时接受档位名（'rare'）和 S3 的物品 id（'hotdog_rare'）。
local function NormalizeQuality(item)
    local value = tostring(item or '')
    local tier = value:match('^hotdog_(%a+)$')
    return tier or value
end

local function ToVec3(value)
    if type(value) ~= 'table' and type(value) ~= 'vector3' then return nil end
    local x, y, z = value.x, value.y, value.z
    if type(x) ~= 'number' or type(y) ~= 'number' then return nil end
    return vector3(x, y, tonumber(z) or 0.0)
end

--- NUI / 暂停菜单有焦点时，Y/N/E/ALT 不该穿透到游戏世界。
--- 玩家可见的提示。走 qb-core 的原生通知（与全仓其它资源一致），
-- 不用 chat：chat 会被别的消息顶掉，而这几条都是「刚做完一件事」的即时回执。
local function Notify(text, kind, duration)
    TriggerEvent('QBCore:Notify', text, kind or 'primary', duration or 4000)
end

local function UiHasFocus()
    local nui = type(IsNuiFocused) == 'function' and NativeBool(IsNuiFocused())
    local pause = type(IsPauseMenuActive) == 'function' and NativeBool(IsPauseMenuActive())
    return nui or pause
end

--- 报价面板开着（且顾客已到位）时，E/G 必须无效。
--- #490 起报价不再申请 NUI 焦点，旧代码靠 Focus.IsActive() 顺带挡住 E/G 的前提没了；
--- UX §3.7「报价打开时不能做热狗/打烊」必须显式判，否则 E 会把摊子关了、G 会开小游戏。
local function OfferModalActive()
    return ActiveOffer ~= nil and ActiveOffer.arrived == true
end

local function IsDeadPed(ped)
    return type(IsEntityDead) == 'function' and NativeBool(IsEntityDead(ped))
end

-- ==============================================================
-- 中文必须用自带字体：GTA 内置字体没有 CJK 字形
--
-- 真机实测：原来的状态条整排画成 □□□（中文全丢），因为 SetTextFont(4) 只有拉丁字形。
-- FiveM 的 RegisterFontFile 可以从资源里加载字体并返回一个 id，把它交给 SetTextFont
-- 就能正常显示中文。字体是 NotoSansSC 的子集（约 450 KB，见 tools/dev/build_quest_font.py）。
-- ==============================================================

local UI_FONT = 4   -- 回退值：字体加载失败时至少英文数字还能看
CreateThread(function()
    local ok, id = pcall(function() return RegisterFontFile('fonts/hotdog_ui.ttf') end)
    if ok and type(id) == 'number' and id > 0 then
        UI_FONT = id
    else
        print('[quest-hotdog-vendor] ⚠️ 中文字体加载失败，界面文字会显示成方块')
    end
end)

-- ==============================================================
-- 绘制助手：全部原生 DrawText / DrawRect，不引 NUI
-- ==============================================================

local function DrawText2D(x, y, text, scale, colour, centered)
    if type(text) ~= 'string' or text == '' then return end
    local c = colour or COLOR.white
    SetTextFont(UI_FONT)
    SetTextScale(scale or 0.32, scale or 0.32)
    SetTextColour(c[1], c[2], c[3], c[4] or 255)
    SetTextDropShadow()
    SetTextOutline()
    if centered then
        SetTextCentre(true)
    end
    BeginTextCommandDisplayText('STRING')
    AddTextComponentSubstringPlayerName(text)
    EndTextCommandDisplayText(x, y)
end

local function DrawPanel(x, y, w, h, alpha)
    DrawRect(x + w * 0.5, y + h * 0.5, w, h, 8, 8, 8, alpha or 180)
end

-- 3D 文字统一走 core-framework 的共享实现：
--   * [custom] 里自己再写一份 DrawText3D 会撞复用闸（这份预算只剩 4 份，qb-* 上游占着）；
--   * core-framework 在 fxmanifest 里排在本资源之前，加载期就包含 `@core-framework/client/shared.lua`，
--     所以这里不需要 fallback —— 真缺了它，是整个依赖坏了，不是这一句该兜的事。
local function DrawBoothText3D(x, y, z, text)
    CFShared.DrawText3D(x, y, z, text, UI_FONT)
end

-- ==============================================================
-- 摊位归属
--
-- 缺省按“摊主”处理：本片契约里 vendorState 是发给摊主的。
-- 广播给买家时必须显式带 isOwner=false（或 ownerSource / ownerCitizenid），
-- 否则买家会看到“收摊”提示并误发开卖/收摊请求。客户端这条判断只影响
-- 显示哪套 UI；开卖/收摊的权限仍由服务端裁决。
-- ==============================================================

local function IsOwnPayload(payload)
    local isOwner = payload.isOwner
    if isOwner == nil then isOwner = payload.is_owner end
    if isOwner ~= nil then return isOwner == true end

    local ownerSource = NumberOr(payload.ownerSource or payload.owner_source, 0)
    if ownerSource > 0 then
        return ownerSource == GetPlayerServerId(PlayerId())
    end

    local ownerCitizenid = payload.ownerCitizenid or payload.owner_citizenid
    if type(ownerCitizenid) == 'string' and ownerCitizenid ~= '' and QBCore then
        local ok, data = pcall(function() return QBCore.Functions.GetPlayerData() end)
        if ok and type(data) == 'table' and data.citizenid then
            return tostring(data.citizenid) == ownerCitizenid
        end
    end

    return true
end

--- 摊位坐标：优先用服务端给的；没给就按 netId 反查实体。
--- 只用于距离和提示位置，不参与任何裁决。
local function CoordsFromPayload(payload, boothNetId)
    local coords = ToVec3(payload.coords)
    if coords then return coords end

    local entity = NetworkGetEntityFromNetworkId(boothNetId)
    if entity and entity ~= 0 and NativeBool(DoesEntityExist(entity)) then
        return GetEntityCoords(entity)
    end
    return nil
end

--- 找最近的摊位。wantOwn=true 只找摊主自己的，false 只找别人的。
local function NearestBooth(pedCoords, maxDistance, wantOwn)
    local best, bestDistance = nil, nil
    for _, booth in pairs(Booths) do
        if booth.coords and booth.isOwner == wantOwn then
            local distance = #(pedCoords - booth.coords)
            if distance <= maxDistance and (not bestDistance or distance < bestDistance) then
                best, bestDistance = booth, distance
            end
        end
    end
    return best, bestDistance
end

-- ==============================================================
-- 清理
-- ==============================================================

-- ==============================================================
-- 顾客 ped：报价来了才出现在摊位旁，报价结束就删掉
--
-- 为什么由客户端生成：顾客是**表现**，不是权威状态。服务端已经决定了
-- 「现在可以来一位」以及「这位要买什么、多少钱」；ped 只是把这件事画出来。
-- 让服务端 spawn 会多一条实体生命周期要走注册表，而它一秒钟就不在了。
-- ==============================================================

local CUSTOMER_MODELS = { 'a_m_m_farmer_01', 'a_m_y_business_01', 'a_f_y_tourist_01' }

-- 走位区间：远处生成、走到摊位前，不再原地出现（UX 的 NONE → INBOUND → WAITING）。
-- [quest-hotdog-inbound] begin
local INBOUND_MIN_M = 25.0
local INBOUND_MAX_M = 40.0

--- 走位生成点：纯几何，不碰 native（单测探针可以脱离 FiveM 跑）。
--- 距离夹到 [25, 40]（越界参数夹紧而不是报错），z 用摊位高度。
---@param boothCoords table|vector3
---@param angleDeg number|nil
---@param distanceM number|nil
---@return table { x, y, z }
local function PickSpawnPoint(boothCoords, angleDeg, distanceM)
    local bx = tonumber(boothCoords and boothCoords.x) or 0.0
    local by = tonumber(boothCoords and boothCoords.y) or 0.0
    local bz = tonumber(boothCoords and boothCoords.z) or 0.0

    local distance = tonumber(distanceM)
    if not distance or distance ~= distance then distance = INBOUND_MIN_M end
    if distance < INBOUND_MIN_M then distance = INBOUND_MIN_M end
    if distance > INBOUND_MAX_M then distance = INBOUND_MAX_M end

    local angle = tonumber(angleDeg)
    if not angle or angle ~= angle then angle = 0.0 end
    angle = angle % 360.0
    local radians = math.rad(angle)

    return {
        x = bx + math.cos(radians) * distance,
        y = by + math.sin(radians) * distance,
        z = bz,
    }
end
-- [quest-hotdog-inbound] end

-- ==============================================================
-- 顾客离场：到店 → 交易 → 走人，完整生命周期（#507）
--
-- 真机：成交后 NPC 原地不动，后来的顾客继续刷，最后十几个人挤在摊前。
-- 现在每位顾客都要走完「等待 → 离场」，由既有主循环增量推进：
--   * 成交：短动作（≤1.5 s）→ 沿来路方向走 25–40 m → 到达或 15 s 超时删 ped；
--   * 拒绝：不满动作（≤1 s）→ 同上；
--   * 报价超时：不播动作，直接走；
--   * 会话结束（收摊 / 失败 / 断线 / 资源停止）：一次删掉本摊全部顾客。
-- 离场记录与 ActiveOffer 分开存：离场中的 ped 不占下一位顾客的进店名额。
-- ==============================================================

-- [quest-hotdog-departure] begin
-- 动作只有四种（调用方按 kind 执行 native）：
--   clear_all  会话结束：一次清掉本摊全部顾客（含离场中的）
--   pose_leave 先原地播动作，动作结束再走（pose = 'wave' | 'sulk'）
--   leave      不播动作，直接走
--   delete     这一位走完（到达或超时），删掉
local DEPART_POSE_DEAL_MS = 1200       -- 成交动作，上限 1.5 s
local DEPART_POSE_REJECT_MS = 900      -- 拒绝动作，上限 1 s
local DEPART_WALK_TIMEOUT_MS = 15000   -- 离场走位上限

--- 纯状态机：顾客记录 + 事件 → 动作（nil = 不用做事）。
---@param customer table|nil { state='waiting'|'posing'|'walking', walkDeadlineMs=number|nil }
---@param event string 'deal'|'reject'|'timeout'|'pose_done'|'arrived'|'tick'|'session_end'
---@param now number|nil 主循环时钟（GetGameTimer）
---@return table|nil action
local function DepartureAction(customer, event, now)
    if type(customer) ~= 'table' then return nil end

    -- 会话结束优先于个人状态：等待 / 播动作 / 走到一半的都一起清。
    if event == 'session_end' then return { kind = 'clear_all' } end

    local state = customer.state
    if state == 'walking' then
        if event == 'arrived' then return { kind = 'delete' } end
        if event == 'tick' then
            local deadline = tonumber(customer.walkDeadlineMs) or 0
            local clock = tonumber(now) or 0
            if deadline > 0 and clock >= deadline then return { kind = 'delete' } end
        end
        return nil
    end

    if state == 'posing' then
        if event == 'pose_done' then return { kind = 'leave' } end
        return nil
    end

    if state == 'waiting' then
        if event == 'deal' then
            return { kind = 'pose_leave', pose = 'wave', poseMs = DEPART_POSE_DEAL_MS }
        end
        if event == 'reject' then
            return { kind = 'pose_leave', pose = 'sulk', poseMs = DEPART_POSE_REJECT_MS }
        end
        if event == 'timeout' then return { kind = 'leave' } end
    end
    return nil
end
-- [quest-hotdog-departure] end

local DEPART_WALK_MIN_M = 25.0        -- 离场点距摊位至少这么远
local DEPART_WALK_MAX_M = 40.0        -- 离场点距摊位最多这么远
local DEPART_ARRIVE_M = 2.0           -- 走到离场点这么近就算到达

--- 删除一个顾客 ped，并从离场登记表里删掉。
local function DeleteCustomerPed(ped)
    if not ped then return end
    if NativeBool(DoesEntityExist(ped)) then
        pcall(function()
            SetEntityAsMissionEntity(ped, true, true)
            DeleteEntity(ped)
        end)
    end
    DepartingCustomers[ped] = nil
end

--- 会话结束：一次删掉本摊全部顾客。filter=nil 清全部（资源停止）。
--- filter 可带 questId / boothNetId，命中任一就算本摊。
local function ClearDepartingCustomers(filter)
    for ped, record in pairs(DepartingCustomers) do
        local match = filter == nil
            or (filter.questId ~= nil and record.questId == filter.questId)
            or (filter.boothNetId ~= nil and filter.boothNetId ~= 0
                and record.boothNetId == filter.boothNetId)
        if match then DeleteCustomerPed(ped) end
    end
end

--- 执行状态机动作。所有 native 都 pcall：ped 可能在动作落地前被别的脚本删掉。
local function ApplyDepartureAction(record, action, now)
    if type(record) ~= 'table' or type(action) ~= 'table' then return end
    local ped = record.ped
    if not ped then return end

    if action.kind == 'pose_leave' then
        record.state = 'posing'
        record.pose = action.pose
        record.poseUntilMs = now + (tonumber(action.poseMs) or 0)
        -- 成交用开心动作，拒绝用不满动作；动作结束后由主循环切到走位。
        local scenario = action.pose == 'wave'
            and 'WORLD_HUMAN_CHEERING' or 'WORLD_HUMAN_STAND_IMPATIENT'
        pcall(function()
            FreezeEntityPosition(ped, true)
            TaskStartScenarioInPlace(ped, scenario, 0, true)
        end)
        return
    end

    if action.kind == 'leave' then
        record.state = 'walking'
        record.walkDeadlineMs = now + DEPART_WALK_TIMEOUT_MS

        local origin = record.boothCoords
        if not origin then
            local ok, coords = pcall(GetEntityCoords, ped)
            if ok then origin = coords end
        end
        if not origin then
            -- 连自己的坐标都拿不到：直接删，别留一个永远走不完的登记。
            DeleteCustomerPed(ped)
            return
        end

        -- 沿来路返回：生成点与摊位连线的同一角度，距离 25–40 m。
        local angle = tonumber(record.angleDeg) or math.random(0, 359)
        local distance = math.random(math.floor(DEPART_WALK_MIN_M),
            math.floor(DEPART_WALK_MAX_M))
        record.exit = PickSpawnPoint(origin, angle, distance)

        -- 不瞬移：离场只发走位任务；途中被删是允许的。
        pcall(function()
            ClearPedTasks(ped)
            FreezeEntityPosition(ped, false)
            TaskGoToCoordAnyMeans(ped, record.exit.x, record.exit.y, record.exit.z,
                1.0, 0, false, 786603, 0.0)
        end)
        return
    end

    if action.kind == 'delete' then
        DeleteCustomerPed(ped)
        return
    end

    if action.kind == 'clear_all' then
        ClearDepartingCustomers()
    end
end

--- 开始离场。offer 只用于拿摊位坐标 / 来路角度 / questId / boothNetId。
local function BeginCustomerDeparture(ped, event, offer)
    if not ped or not NativeBool(DoesEntityExist(ped)) then return end
    if DepartingCustomers[ped] then return end   -- 已经在离场，不重复登记

    local record = {
        ped = ped,
        state = 'waiting',
        questId = offer and offer.questId or nil,
        boothNetId = offer and offer.boothNetId or 0,
        boothCoords = offer and offer.boothCoords or nil,
        angleDeg = offer and offer.inboundAngleDeg or nil,
    }
    DepartingCustomers[ped] = record
    local now = GetGameTimer()
    ApplyDepartureAction(record, DepartureAction(record, event, now), now)
end

--- 主循环每轮调用：动作结束 → 走位 → 到达/超时删除。不新开轮询。
local function UpdateDepartingCustomers(now)
    for ped, record in pairs(DepartingCustomers) do
        if not NativeBool(DoesEntityExist(ped)) then
            -- 已被别的路径删掉（例如玩家死亡 / 会话清理）：只删登记。
            DepartingCustomers[ped] = nil
        else
            local event = nil
            if record.state == 'posing' then
                if now >= (record.poseUntilMs or 0) then event = 'pose_done' end
            elseif record.state == 'walking' then
                local exit = record.exit
                if exit then
                    local coords = GetEntityCoords(ped)
                    local dx, dy = coords.x - exit.x, coords.y - exit.y
                    if (dx * dx + dy * dy) <= DEPART_ARRIVE_M * DEPART_ARRIVE_M then
                        event = 'arrived'
                    end
                end
                if not event and now >= (record.walkDeadlineMs or 0) then
                    event = 'tick'
                end
            end
            if event then
                ApplyDepartureAction(record, DepartureAction(record, event, now), now)
            end
        end
    end
end

local INBOUND_ARRIVE_M = 2.4          -- 走到摊位外这么远就进 WAITING
local INBOUND_TIMEOUT_MS = 45000      -- 走位上限；超时拉到位，不让面板永远等
local INBOUND_POLL_MS = 500           -- SetTimeout 链的检查间隔（不新开 Wait(0) 循环）
local INBOUND_NO_COLLISION_MS = 3000  -- 刚出现的 3 秒内不跟玩家碰撞，避免被挤飞

---@return number|nil ped
---@return table|nil inbound 走位信息 { angleDeg, distance, target }
local function SpawnCustomerPed(boothCoords)
    -- vector3 在 FiveM 里 type() 是 'vector3'，不是 'table'：两种都要收。
    if (type(boothCoords) ~= 'table' and type(boothCoords) ~= 'vector3')
        or type(boothCoords.x) ~= 'number' then
        return nil
    end

    local model = joaat(CUSTOMER_MODELS[math.random(#CUSTOMER_MODELS)])
    RequestModel(model)
    local deadline = GetGameTimer() + 3000
    while not NativeBool(HasModelLoaded(model)) and GetGameTimer() < deadline do
        Wait(50)
    end
    if not NativeBool(HasModelLoaded(model)) then
        SetModelAsNoLongerNeeded(model)
        return nil
    end

    -- 在 25–40 m 外挑一个方向生成，然后走过去。
    local angleDeg = math.random(0, 359)
    local distance = math.random(math.floor(INBOUND_MIN_M), math.floor(INBOUND_MAX_M))
    local spawn = PickSpawnPoint(boothCoords, angleDeg, distance)

    local ped = CreatePed(4, model, spawn.x, spawn.y, spawn.z, 0.0, true, true)
    SetModelAsNoLongerNeeded(model)
    if not ped or ped == 0 or not NativeBool(DoesEntityExist(ped)) then return nil end

    SetEntityAsMissionEntity(ped, true, true)
    SetEntityInvincible(ped, true)
    SetBlockingOfNonTemporaryEvents(ped, true)

    -- 前 3 秒不跟玩家碰撞：刚出现的远程 ped 如果正好在玩家身边，会把玩家挤飞。
    -- 第三参是 thisFrameOnly，所以这 3 秒由主循环每帧续期（见 SustainInboundNoCollision），
    -- 不新开轮询循环；这里只负责到期恢复 ragdoll。
    pcall(function()
        SetEntityNoCollisionEntity(ped, PlayerPedId(), true)
        SetPedCanRagdoll(ped, false)
    end)
    SetTimeout(INBOUND_NO_COLLISION_MS, function()
        if NativeBool(DoesEntityExist(ped)) then
            pcall(function() SetPedCanRagdoll(ped, true) end)
        end
    end)

    -- 目标点在摊位外 2.4 m（与生成点同方向）。AnyMeans 不要求直线可达，会自己绕。
    local radians = math.rad(angleDeg)
    local target = {
        x = boothCoords.x + math.cos(radians) * INBOUND_ARRIVE_M,
        y = boothCoords.y + math.sin(radians) * INBOUND_ARRIVE_M,
        z = boothCoords.z,
    }
    pcall(function()
        TaskGoToCoordAnyMeans(ped, target.x, target.y, target.z, 1.0, 0, false, 786603, 0.0)
    end)

    return ped, { angleDeg = angleDeg, distance = distance, target = target }
end
-- ==============================================================
-- NUI 镜像：界面文字改由 html/vendor.html 画
--
-- 为什么不用原生 DrawText：GTA 内置字体没有 CJK 字形，中文整排是方块；
-- RegisterFontFile 这条路在本 build 上不生效（真机实测仍然方块）。
-- NUI 是 CEF，用系统字体渲染中文没有问题，而且能直接给按钮点击。
--
-- 这里只做「状态 → 消息」的镜像，业务判断全在原来的状态机里，没有搬逻辑。
-- 每条消息都带签名（sig）：状态没变就不重发 —— 主循环是每帧跑的，
-- 每帧发一条 NUI 消息会让 CEF 与 Lua 都白忙。
-- ==============================================================

local NuiMirror = { statusVisible = false, statusSig = '', offerId = nil, offerSig = '', menuSig = '', hintVisible = false }

local function NuiSend(payload)
    SendNUIMessage(payload)
end

-- [quest-hotdog-readout] begin
-- 状态板读数语义（#510）：
--   * 剩余 = 租借会话还剩多久（mm:ss），由同一包里的 expiresAtMs - serverNowMs 得出；
--     ≤0 一律显示「已到期」，不回退成 00:00 或负数。
--   * 顾客提示：报价已到位（顾客站在摊前等 Y/N）优先说「顾客在等您」；
--     只有顾客还在路上、且没有到店报价时才显示距离。
-- 纯函数：不碰 native / 全局，单测探针可以脱离 FiveM 直接跑。
local READOUT_INBOUND_TTL_MS = 60 * 1000

--- 剩余租借毫秒 → 'mm:ss'；nil / 坏形状 → nil；≤0 → '已到期'。
---@param remainingMs number|nil
---@return string|nil
local function FormatRentRemaining(remainingMs)
    local ms = tonumber(remainingMs)
    if not ms or ms ~= ms then return nil end
    if ms <= 0 then return '已到期' end
    -- 向上取整到秒：还剩 1–999 ms 时显示 00:01，而不是提前归零。
    local totalSeconds = math.ceil(ms / 1000)
    return ('%02d:%02d'):format(math.floor(totalSeconds / 60), totalSeconds % 60)
end

--- 顾客提示（纯函数）。
---@param state table|nil {
---   hasOffer  = boolean,      -- 报价已到位（顾客在等 Y/N）
---   inbound   = boolean,      -- 顾客在途（还没到店）
---   distance  = number|nil,   -- 距摊位米数
---   ageMs     = number|nil,   -- 在途状态已持续多久
---   pedExists = boolean|nil,  -- 在途 ped 是否还在
--- }
---@return string|nil
local function CustomerHint(state)
    if type(state) ~= 'table' then return nil end

    -- 顾客已经到店：距离字段可能还是走位时的旧值，必须让“在等您”覆盖它。
    if state.hasOffer == true then return '顾客在等您' end

    if state.inbound ~= true then return nil end
    -- 顾客被删 / 走位状态卡住超过 60 s：清空距离，不显示一个永远不动的旧读数。
    if state.pedExists == false then return nil end
    if (tonumber(state.ageMs) or 0) > READOUT_INBOUND_TTL_MS then return nil end

    local meters = tonumber(state.distance)
    if not meters or meters ~= meters then
        return '顾客正在走来'
    end
    -- 四舍五入到 5 m 档：报一个大致距离就够，别让状态条每 500 ms 跳一个数。
    local rounded = math.max(5, math.floor((meters + 2.5) / 5) * 5)
    return ('顾客正在走来（约 %d 米）'):format(rounded)
end
-- [quest-hotdog-readout] end

--- 租借到期预警（#509）：服务端每秒推一次 vendorState，HUD 用它带的 expiresAtMs
--- （Unix epoch ms）减同一包的 serverNowMs 算剩余，剩 ≤ 120 s 时提醒一次。
--- 标记按「会话」记（questId + 截止时刻）：同一会话不刷屏，换新会话会重新提醒。
--- 不用客户端 os.time() 直接减 expiresAtMs —— 两边时钟不同源。
local RENTAL_WARN_MS = 120 * 1000
local RentalWarnedKey = nil

local function WarnRentalExpiry(booth)
    local expiresAtMs = tonumber(booth and booth.expiresAtMs) or 0
    if expiresAtMs <= 0 then return end
    local serverNowMs = tonumber(booth.serverNowMs) or 0
    if serverNowMs <= 0 then serverNowMs = os.time() * 1000 end
    local remainingMs = expiresAtMs - serverNowMs
    if remainingMs <= 0 or remainingMs > RENTAL_WARN_MS then return end

    local key = ('%s|%s'):format(tostring(booth.questId), tostring(expiresAtMs))
    if RentalWarnedKey == key then return end
    RentalWarnedKey = key
    Notify('⏰ 还剩 2 分钟，超时将没收押金', 'error', 8000)
end

local function PushStatus(booth, now)
    local pending = booth.pendingUntil and now < booth.pendingUntil

    -- #510：顾客提示只有两种来源，优先级写死：
    --   1. 报价已到位（顾客站在摊前等 Y/N）→「顾客在等您」；
    --   2. 顾客仍在路上 → 距离（超过 60 s 或 ped 被删时 CustomerHint 返回 nil）。
    -- 两个分支都只认本摊的报价；别的摊的报价不能污染自己的状态条。
    local offerForBooth = ActiveOffer and (not ActiveOffer.boothNetId
        or ActiveOffer.boothNetId == 0 or ActiveOffer.boothNetId == booth.boothNetId)
    local customerHint = nil
    if offerForBooth and ActiveOffer.arrived == true then
        customerHint = CustomerHint({ hasOffer = true })
    elseif offerForBooth then
        customerHint = CustomerHint({
            inbound = true,
            distance = ActiveOffer.inboundDistance,
            ageMs = now - (ActiveOffer.receivedAt or now),
            pedExists = ActiveOffer.localPed == nil
                or NativeBool(DoesEntityExist(ActiveOffer.localPed)),
        })
    end

    local hint = customerHint
    if not hint then
        if pending then
            hint = '[E] 收摊中…'
        elseif booth.state == 'open' then
            hint = booth.raw > 0 and '[E] 收摊 · [G] 做热狗' or '[E] 收摊（原料用完了）'
        else
            hint = '已收摊 · 回租赁点结算'
        end
    end

    -- 剩余时间：服务端给的是租借会话的绝对截止时刻（epoch ms）+ 发送时的服务端
    -- 墙钟。客户端只做一次减法，之后由 HTML 本地倒计时；不每秒回服务端问。
    -- 拿不到租借会话（expiresAtMs=nil）时不显示倒计时，而不是编一个 0。
    local remainingMs = nil
    if (booth.expiresAtMs or 0) > 0 then
        local serverNow = (booth.serverNowMs or 0) > 0
            and booth.serverNowMs or (os.time() * 1000)
        remainingMs = math.max(0, booth.expiresAtMs - serverNow)
    end
    -- #510：语义写死成「剩余 mm:ss」；0 / 负数显示「已到期」，与 #509 的强制收摊一致。
    local remainingText = FormatRentRemaining(remainingMs)

    local sig = ('%s|%d|%d|%d|%d|%d|%d|%d|%d|%s|%s'):format(
        tostring(booth.state), booth.stock.exotic, booth.stock.rare, booth.stock.common,
        booth.raw, booth.served, booth.sold, booth.deposit, booth.expiresAtMs,
        Money(booth.revenue), hint)
    if sig == NuiMirror.statusSig and NuiMirror.statusVisible then return end
    NuiMirror.statusSig = sig
    NuiMirror.statusVisible = true

    NuiSend({
        action = 'status', visible = true, state = booth.state,
        stock = booth.stock, raw = booth.raw, sold = booth.sold,
        served = booth.served, deposit = booth.deposit,
        expiresAtMs = booth.expiresAtMs, remainingMs = remainingMs,
        remainingText = remainingText,
        revenue = tonumber(Money(booth.revenue)) or 0, hint = hint,
        questId = booth.questId,
    })
end

local function HideStatus()
    if not NuiMirror.statusVisible then return end
    NuiMirror.statusVisible = false
    NuiMirror.statusSig = ''
    NuiSend({ action = 'status', visible = false })
end

local function HideOffer()
    NuiMirror.offerId = nil
    NuiMirror.offerSig = ''
    NuiSend({ action = 'offer', visible = false })
    Focus.ReleaseOwner('offer')
end

--- 顾客报价（HTML 里自己跑倒计时条，所以只在换人时发一次）
local function PushOffer()
    local offer = ActiveOffer
    if not offer then
        if NuiMirror.offerId then
            NuiMirror.offerId = nil
            NuiMirror.offerSig = ''
            NuiSend({ action = 'offer', visible = false })
        end
        -- 报价被 ResolveOffer 直接置空时不会走 HideOffer；这里兜底释放可能残留的
        -- owner（#490 起报价不再申请焦点，Release 是幂等的，留着防旧版本热重载）。
        Focus.ReleaseOwner('offer')
        return
    end

    -- INBOUND 阶段只走状态条（见 PushStatus），不出面板、不抢焦点、不显示倒计时。
    if not offer.arrived then
        if NuiMirror.offerId then HideOffer() end
        return
    end

    local sig = ('%s|%d|%d'):format(tostring(offer.offerId), offer.count, offer.price)
    if sig ~= NuiMirror.offerSig then
        NuiMirror.offerSig = sig
        NuiMirror.offerId = offer.offerId

        local qualityLabel = ({ exotic = '异域热狗', rare = '稀有热狗', common = '普通热狗' })[offer.item]
            or '热狗'
        NuiSend({
            action = 'offer', visible = true,
            offerId = offer.offerId,
            label = qualityLabel,
            count = offer.count,
            price = offer.price,
            unitPrice = offer.unitPrice,
            -- 到位后 expiresAt 已经换成「到位 + 耐心」，这里只显示决策窗口那一段。
            remainingMs = math.max(0, (offer.expiresAt or 0) - GetGameTimer()),
        })
    end

    -- 报价面板是纯展示 + 键位提示，#490 起**不再申请 NUI 焦点**：
    --   * 面板不需要 CEF 输入，按键由主循环的 IsRawKeyDown 轮询负责；
    --   * 一旦抢焦点，RegisterKeyMapping 不再派发，而 CEF 的 keydown 又可能落在
    --     custom-ui 的全局输入层上 —— 两条路径会同时死（真机已取证）。
    -- 购买菜单仍然申请焦点（它有鼠标行点击），但菜单键同样有原始按键兜底。
end

--- 买家提示（ALT 购买 / 摊主不在 / 打烊）
local function PushBuyerHint(booth)
    local text, ok
    if booth.state ~= 'open' then
        text, ok = '热狗摊打烊中', false
    elseif booth.ownerAway then
        text, ok = '摊主走开了', false
    else
        text, ok = '[ALT] 购买热狗', true
    end
    if NuiMirror.hintSig == text then return end
    NuiMirror.hintSig = text
    NuiMirror.hintVisible = true
    NuiSend({ action = 'hint', visible = true, text = text, enabled = ok })
end

local function HideBuyerHint()
    if not NuiMirror.hintVisible then return end
    NuiMirror.hintVisible = false
    NuiMirror.hintSig = nil
    NuiSend({ action = 'hint', visible = false })
end
-- 会话结束类原因：顾客不等 15 s 走位，随会话一起清掉。
-- 其余原因（timeout / server_cleared / dead / nui_close / replaced）走正常离场。
local SESSION_END_REASONS = {
    booth_closed = true,
    reopened = true,
    completed = true,
    failed = true,
    abandoned = true,
    dropped = true,
    resourceStop = true,
}

local function ClearOffer(reason)
    local offer = ActiveOffer
    ActiveOffer = nil
    HideOffer()
    if not offer then return end

    -- localPed 归客户端（走位顾客）；npcOwned 是接线方明确把网络 ped 的
    -- 删除权交给客户端时才动，避免和服务端生成方重复删除打架。
    if offer.localPed then
        if SESSION_END_REASONS[reason] then
            -- 会话结束：不演离场动作，本摊顾客一次清完。
            ClearDepartingCustomers({
                questId = offer.questId,
                boothNetId = offer.boothNetId,
            })
            if NativeBool(DoesEntityExist(offer.localPed)) then
                DeleteEntity(offer.localPed)
            end
            DepartingCustomers[offer.localPed] = nil
        else
            -- 成交 / 拒绝在 ResolveOffer 里已经先登记；这里兜住超时、换人、
            -- 玩家死亡、Esc 关面板等路径：顾客直接走，不播动作。
            BeginCustomerDeparture(offer.localPed, 'timeout', offer)
        end
    end
    if offer.npcOwned and offer.npcNetId > 0 then
        local entity = NetworkGetEntityFromNetworkId(offer.npcNetId)
        if entity and entity ~= 0 and NativeBool(DoesEntityExist(entity)) then
            SetEntityAsMissionEntity(entity, true, true)
            DeleteEntity(entity)
        end
    end

    if reason then
        print(('[quest-hotdog-vendor] 报价清理：%s (%s)')
            :format(tostring(offer.offerId), tostring(reason)))
    end
end

-- ==============================================================
-- INBOUND：顾客从 25–40 m 外走到摊位前才进入 WAITING
--
-- 不能用 `while true … Wait(0)`：主循环已经有一条逐帧路径，再开一条会吃满 tick。
-- 这里用 SetTimeout 链（500 ms 一次，最多 45 s），每次只做「还在同一张报价吗 →
-- 距离够近了吗」两件事。报价被清掉 / 换人时链自然停（ActiveOffer 校验）。
-- ==============================================================

--- 进入 WAITING：把倒计时换成「到位 + 耐心」，面板这一刻才允许出现。
local function FinishInbound(offer, ped, inbound, reason, distance)
    local now = GetGameTimer()
    local patience = math.max(1000, NumberOr(offer.patienceMs, FALLBACK_PATIENCE_MS))

    offer.arrived = true
    offer.inboundDistance = nil
    -- 服务端仍有绝对过期时刻：这里取 min(服务端截止, 到位 + 耐心)，客户端不能比服务端活得久。
    local absolute = NumberOr(offer.absoluteExpiresAt, now + patience)
    if absolute <= 0 then absolute = now + patience end
    offer.expiresAt = math.min(absolute, now + patience)

    if ped and NativeBool(DoesEntityExist(ped)) then
        if reason == 'timeout' and inbound and inbound.target then
            SetEntityCoords(ped, inbound.target.x, inbound.target.y, inbound.target.z,
                false, false, false, false)
        end
        pcall(function() TaskTurnPedToFaceEntity(ped, PlayerPedId(), 1500) end)
        -- 到位后才冻结：走位期间冻结会让 ped 原地踏步。
        pcall(function() FreezeEntityPosition(ped, true) end)
        -- 到位这一刻也可能正好在玩家身边：再关掉碰撞 3 秒，避免把玩家挤开。
        offer.noCollisionUntil = now + INBOUND_NO_COLLISION_MS
    end

    if reason == 'timeout' then
        print(('[quest-hotdog-vendor] 顾客走位超时（%.1f m），已拉到摊位前')
            :format(NumberOr(distance, 0)))
    elseif reason == 'lost' then
        print(('[quest-hotdog-vendor] 顾客实体不在（%.1f m），面板直接进入等待')
            :format(NumberOr(distance, 0)))
    end

    -- 到位后状态条切回正常提示，报价面板由下一次 PushOffer 推出去。
    NuiMirror.offerSig = ''
end

--- 走位检查链。只由 SetTimeout 驱动，不新开轮询循环。
local function WatchInbound(offerId, ped, boothCoords, inbound, startedAt)
    local offer = ActiveOffer
    if not offer or offer.offerId ~= offerId or offer.localPed ~= ped or offer.arrived then
        return
    end

    local exists = ped ~= nil and NativeBool(DoesEntityExist(ped))
    local distance = inbound and inbound.distance or 0.0
    if exists then
        distance = #(GetEntityCoords(ped) - boothCoords)
        offer.inboundDistance = distance
    end

    if exists and distance <= INBOUND_ARRIVE_M then
        FinishInbound(offer, ped, inbound, nil, distance)
        return
    end
    if not exists then
        FinishInbound(offer, nil, inbound, 'lost', distance)
        return
    end
    if GetGameTimer() - startedAt >= INBOUND_TIMEOUT_MS then
        FinishInbound(offer, ped, inbound, 'timeout', distance)
        return
    end

    SetTimeout(INBOUND_POLL_MS, function()
        WatchInbound(offerId, ped, boothCoords, inbound, startedAt)
    end)
end

local function ClearBuyMenu()
    BuyMenu = nil
    NuiMirror.menuSig = ''
    NuiSend({ action = 'menu', visible = false })
    Focus.ReleaseOwner('menu')
end

--- 旁观者记录只在服务端广播半径内有效：离开之后不会再更新，必须清掉。
--- 摊主自己的记录不清（它要留着按 E 收摊 / 看状态条）。
local function PruneBystanderBooths(pedCoords)
    for netId, booth in pairs(Booths) do
        if not booth.isOwner then
            if not booth.coords or #(pedCoords - booth.coords) > PUBLIC_CLEAR_DISTANCE then
                Booths[netId] = nil
                if BuyMenu and BuyMenu.boothNetId == netId then
                    ClearBuyMenu()
                end
            end
        end
    end
end

local function CleanupQuest(questId, reason)
    -- offerId 的序号是每个会话从 1 开始的；任务结束/换会话时必须把
    -- “已经按过 Y/N”的记录一起清掉，否则下一轮第一单会被误吞。
    ResolvedOffers = {}

    if questId then
        if ActiveOffer and ActiveOffer.questId == questId then
            ClearOffer(reason)
        end
        if BuyMenu then
            local booth = Booths[BuyMenu.boothNetId]
            if not booth or booth.questId == questId then
                ClearBuyMenu()
            end
        end
        for netId, booth in pairs(Booths) do
            if booth.questId == questId then
                Booths[netId] = nil
                -- 会话结束：本摊还在离场的顾客也一起删掉。
                ClearDepartingCustomers({ boothNetId = netId })
            end
        end
        -- 摊位记录已经不在时，按 questId 兜底收掉离场登记。
        ClearDepartingCustomers({ questId = questId })
    else
        ClearOffer(reason)
        ClearBuyMenu()
        Booths = {}
        ClearDepartingCustomers()
    end
end

-- ==============================================================
-- 下行事件 1：摊位状态
-- ==============================================================

RegisterNetEvent('quest:client:vendorState', function(payload)
    if type(payload) ~= 'table' then return end

    -- 旁观者推送（服务端 Broadcast.Scope）：只用于买家菜单 / 提示。
    -- payload 字段白名单见 server/quest_vendor_bridge.lua 的 BuildBystanderPayload。
    local isOwner = IsOwnPayload(payload)
    if not isOwner then
        local boothNetId = math.floor(NumberOr(payload.boothNetId, 0))
        if boothNetId <= 0 then return end

        -- 摊主本人也在广播半径内。自己的记录以 PushState 单播为准，
        -- 不能被公开广播覆盖成 isOwner=false（否则状态条/收摊会消失）。
        local previous = Booths[boothNetId]
        if previous and previous.isOwner then return end

        local state = payload.state == 'open' and 'open' or 'closed'
        local prices, available = {}, {}
        if type(payload.items) == 'table' then
            for _, row in ipairs(payload.items) do
                if type(row) == 'table' then
                    local quality = NormalizeQuality(row.quality)
                    local unitPrice = NumberOr(row.unitPrice, 0)
                    if QUALITY_LABELS[quality] and unitPrice > 0 then
                        prices[quality] = unitPrice
                        available[quality] = true
                    end
                end
            end
        end

        Booths[boothNetId] = {
            boothNetId = boothNetId,
            coords = CoordsFromPayload(payload, boothNetId) or (previous and previous.coords),
            state = state,
            prices = prices,
            available = available,
            -- 旁观者拿不到库存明细；stock 只留空表，避免其它路径按 nil 索引。
            stock = { common = 0, rare = 0, exotic = 0 },
            isOwner = false,
            updatedAt = GetGameTimer(),
        }

        if state == 'closed' and BuyMenu and BuyMenu.boothNetId == boothNetId then
            ClearBuyMenu()
        end
        return
    end

    local boothNetId = math.floor(NumberOr(payload.boothNetId, 0))
    if boothNetId <= 0 then return end

    local questId = type(payload.questId) == 'string' and payload.questId or nil
    if not questId then return end

    local previous = Booths[boothNetId]
    local stock = type(payload.stock) == 'table' and payload.stock or {}
    local prices = type(payload.prices) == 'table' and payload.prices or {}
    local state = payload.state == 'open' and 'open' or 'closed'

    -- 状态没变时保留“收摊中…”：vendorState 每秒都会推一次，
    -- 不能因为一次普通 update 就把玩家刚按下的请求当成已完成。
    -- 状态真的从 open 翻到 closed（或反过来）时 sameState=false，pending 自然清掉。
    local sameState = previous ~= nil and previous.state == state

    local booth = {
        questId = questId,
        -- stepId 仅保留作展示/关联；收摊推进由服务端 close 动作完成，客户端不再报 nodeComplete
        -- （这个值还是摆摊那一步的 id，拿它上报会被判 Step order violation）。
        stepId = type(payload.stepId) == 'string' and payload.stepId or nil,
        boothNetId = boothNetId,
        coords = CoordsFromPayload(payload, boothNetId) or (previous and previous.coords),
        state = state,
        stock = {
            common = math.max(0, math.floor(NumberOr(stock.common, 0))),
            rare   = math.max(0, math.floor(NumberOr(stock.rare, 0))),
            exotic = math.max(0, math.floor(NumberOr(stock.exotic, 0))),
        },
        raw     = math.max(0, math.floor(NumberOr(payload.raw, 0))),
        prices  = {
            common = NumberOr(prices.common, 0),
            rare   = NumberOr(prices.rare, 0),
            exotic = NumberOr(prices.exotic, 0),
        },
        sold     = math.max(0, math.floor(NumberOr(payload.sold, 0))),
        revenue  = NumberOr(payload.revenue, 0),
        -- S12 状态条新增三项：服务端数出来的已接待顾客数 / 押金托管额 /
        -- 租借会话的绝对截止时刻。旧接线不带这些字段时沿用上一份值。
        served     = math.max(0, math.floor(NumberOr(payload.served,
            previous and previous.served or 0))),
        deposit    = math.max(0, NumberOr(payload.deposit,
            previous and previous.deposit or 0)),
        expiresAtMs = math.max(0, NumberOr(payload.expiresAtMs,
            previous and previous.expiresAtMs or 0)),
        serverNowMs = math.max(0, NumberOr(payload.serverNowMs, 0)),
        ownerAway = payload.ownerAway == true or payload.owner_away == true
            or payload.state == 'away',
        isOwner = true,
        updatedAt = GetGameTimer(),
        pendingAction = sameState and previous.pendingAction or nil,
        pendingUntil = sameState and previous.pendingUntil or nil,
    }
    Booths[boothNetId] = booth

    -- 到期预警走既有 state 推送：服务端每秒推一次，只有摊主会收到 expiresAtMs。
    WarnRentalExpiry(booth)

    if payload.reason == 'opened' then
        -- 新一轮会话的 offer 序号从 1 重新开始（offerId 是 citizenid + seq）。
        -- 不清掉上一轮按过 Y/N 的 id，新会话第一单会被误判成“已经处理过”。
        if not ActiveOffer or not ActiveOffer.questId or ActiveOffer.questId == questId then
            ClearOffer('reopened')
            ResolvedOffers = {}
        end
    end

    if state == 'closed' then
        -- 打烊不是“把摊位忘了”：保留记录，摊主还要靠它按 E 开卖；
        -- 但要清掉一切营业中的瞬时 UI（报价 / 菜单 / 顾客 ped）。
        -- 这就是需求里的“state=closed → 清面板”，不能连开卖提示一起清掉。
        if ActiveOffer and (not ActiveOffer.questId or ActiveOffer.questId == questId) then
            ClearOffer('booth_closed')
        end
        if BuyMenu and BuyMenu.boothNetId == boothNetId then
            ClearBuyMenu()
        end
        -- 收摊 = 会话结束：本摊所有顾客（含已经走到一半的）一次删完。
        ClearDepartingCustomers({ questId = questId, boothNetId = boothNetId })
        if booth.isOwner then
            ResolvedOffers = {}
        end
    end

    -- 可选字段：vendorState.activeOfferId（接线方每秒推状态时带上当前有效报价）。
    -- 服务器已经清掉（过期 / 成交 / 拒绝）而客户端还挂着面板时，这里负责收掉。
    -- 不依赖第三条下行事件，也不会替玩家成交。
    local activeOfferId = payload.activeOfferId
    if activeOfferId == nil then activeOfferId = payload.active_offer_id end
    if activeOfferId ~= nil and ActiveOffer and ActiveOffer.questId == questId then
        local id = tostring(activeOfferId)
        if id == '' or id ~= ActiveOffer.offerId then
            ClearOffer('server_cleared')
        end
    end
end)

-- ==============================================================
-- 下行事件 2：NPC 报价
-- ==============================================================

RegisterNetEvent('quest:client:vendorOffer', function(payload)
    if type(payload) ~= 'table' then return end

    local offerId = tostring(payload.offerId or '')
    if offerId == '' then
        -- 没有 offerId 就没法对单：Y/N 发回去服务端也找不到这条报价。
        -- 常见原因是接线方把内核返回的 offer.offerId 写成了 offer.id（nil 键会被序列化丢掉）。
        print('[quest-hotdog-vendor] ⚠️ vendorOffer 缺少 offerId，已忽略')
        return
    end
    if ResolvedOffers[offerId] then return end

    local now = GetGameTimer()
    local expiresAt = NumberOr(payload.expiresAt, 0)
    local count = math.floor(NumberOr(payload.count, 0))
    if count <= 0 then return end

    -- 顾客上门：世界声 25 m、音量 0.3（interact-sound 服务端会校验文件名/音量并限流）。
    -- 放在所有校验之后：重复的 offerId 会被上面的 ResolvedOffers 挡掉，不会叠音。
    TriggerServerEvent('InteractSound_SV:PlayWithinDistance', 25.0, 'doorbell', 0.3)

    -- 服务端与客户端的 GetGameTimer 不同源（服务器进程启动时刻 ≠ 客户端游戏启动时刻）。
    -- 正确的做法是接线方发 remainingMs（= offer.expiresAt - QuestVendor.Now()），
    -- 客户端换算成本地截止时间；下面的兜底只是让旧接线不至于把面板永远吞掉。
    local remaining = NumberOr(payload.remainingMs or payload.remaining_ms, 0)
    if remaining <= 0 then
        local absolute = expiresAt - now
        if absolute > 0 and absolute <= MAX_PLAUSIBLE_MS then
            -- 接线方已经把 expiresAt 换到了客户端时钟
            remaining = absolute
        elseif expiresAt > 0 and expiresAt <= MAX_PLAUSIBLE_MS then
            -- 接线方把“剩余毫秒”直接塞进了 expiresAt
            remaining = expiresAt
        else
            -- 两套时钟不同源，又没有 remainingMs：退回服务端默认耐心。
            -- 这是显示层的兜底，不参与成交；真正的修复在 quest_vendor_bridge.lua。
            remaining = FALLBACK_PATIENCE_MS
        end
    end
    expiresAt = now + remaining

    -- 服务端把报价生命周期拆成「走位预算 + 决策耐心」两段发下来：
    --   * inboundMs：顾客从 25–40 m 走过来的预算；
    --   * patienceMs：到位后才开始算的决策窗口。
    -- 旧接线没有这两个字段时，用 remaining 近似（面板仍然可用，只是不拆段）。
    local inboundMs = math.max(0, NumberOr(payload.inboundMs or payload.inbound_ms, 0))
    local patienceMs = NumberOr(payload.patienceMs or payload.patience_ms, 0)
    if patienceMs <= 0 then
        if inboundMs > 0 and remaining > inboundMs then
            patienceMs = remaining - inboundMs
        else
            patienceMs = remaining
        end
    end
    patienceMs = math.max(1000, patienceMs)

    local unitPrice = NumberOr(payload.unitPrice or payload.unit_price, 0)
    if unitPrice <= 0 and count > 0 then
        -- 仅用于显示「$9/份」；成交金额仍以服务端返回的 price 为准。
        unitPrice = math.floor(NumberOr(payload.price, 0) / count + 0.5)
    end

    -- 同一时刻只显示一个报价：新报价直接替换旧的（需求明确）。
    -- 先走一遍 ClearOffer，旧报价如果带客户端 ped 才不会漏删。
    if ActiveOffer and ActiveOffer.offerId ~= offerId then
        ClearOffer('replaced')
    end

    local boothCoords = CoordsFromPayload(payload, math.floor(NumberOr(payload.boothNetId, 0)))

    ActiveOffer = {
        offerId = offerId,
        questId = type(payload.questId) == 'string' and payload.questId or nil,
        -- 状态条要用它判断「这张报价是不是我这个摊的」
        boothNetId = math.floor(NumberOr(payload.boothNetId, 0)),
        npcNetId = math.floor(NumberOr(payload.npcNetId, 0)),
        item = NormalizeQuality(payload.item),
        count = count,
        unitPrice = unitPrice,
        price = NumberOr(payload.price, 0),
        -- 到位前用服务端给的绝对截止（走位预算 + 耐心）；到位后改成「到位 + 耐心」。
        expiresAt = expiresAt,
        absoluteExpiresAt = expiresAt,
        patienceMs = patienceMs,
        inboundMs = inboundMs,
        arrived = false,
        inboundDistance = nil,
        receivedAt = now,
        initialMs = math.max(1000, remaining),
        npcOwned = payload.npcOwned == true or payload.npc_owned == true,
        -- 离场要用：摊位坐标 + 生成时的来路角度（SpawnCustomerPed 回来后补）。
        boothCoords = boothCoords,
        inboundAngleDeg = nil,
        localPed = nil,
    }

    -- 生成 ped 必须在新线程里做：RequestModel 会 yield，而 Wait 不能在网络事件
    -- 回调里直接调。生成完先确认「还是这一张报价」再挂上去，否则会把刚被替换掉的
    -- 报价的 ped 挂到新报价上（然后两边都不会删）。
    local wantOfferId = offerId
    CreateThread(function()
        local ped, inbound = SpawnCustomerPed(boothCoords)
        if not ped then
            -- 实体生成失败（模型没加载 / 摊位实体没流进来）不能把面板一起吞掉：
            -- 服务端已经开了报价，玩家至少要有 Y/N。记一行日志再直接进 WAITING。
            if ActiveOffer and ActiveOffer.offerId == wantOfferId then
                FinishInbound(ActiveOffer, nil, nil, 'lost', 0)
            end
            return
        end
        if not ActiveOffer or ActiveOffer.offerId ~= wantOfferId then
            -- 报价已经换人/结束了：这份 ped 立刻删，别留一个没人管的 NPC 站街上
            SetEntityAsMissionEntity(ped, true, true)
            DeleteEntity(ped)
            return
        end
        ActiveOffer.localPed = ped
        ActiveOffer.inboundDistance = inbound and inbound.distance or nil
        -- 来路角度：从摊位指向生成点；离场沿同一角度走回去。
        ActiveOffer.inboundAngleDeg = inbound and inbound.angleDeg or nil
        -- 生成后的前 3 秒由主循环每帧续期「不与玩家碰撞」，避免把玩家挤飞。
        ActiveOffer.noCollisionUntil = GetGameTimer() + INBOUND_NO_COLLISION_MS
        -- 从生成那一刻开始算走位预算；到位/超时后面板才会出现。
        WatchInbound(wantOfferId, ped, boothCoords, inbound, GetGameTimer())
    end)
end)

-- ==============================================================
-- 摊主动作：开卖 / 收摊
-- ==============================================================

local function HandleOwnerInteract()
    -- 报价面板开着时 E 不该穿透到摊位（面板里的 Y/N 才是当前动作）。
    if UiHasFocus() or Focus.IsActive() or OfferModalActive() then return end

    local now = GetGameTimer()
    local ped = PlayerPedId()
    if IsDeadPed(ped) then return end
    if NativeBool(IsPedInAnyVehicle(ped, false)) then return end

    local booth = NearestBooth(GetEntityCoords(ped), OWNER_DISTANCE, true)
    if not booth then return end
    if booth.pendingUntil and now < booth.pendingUntil then return end

    -- 本地只发请求；state 的最终变化以服务端回来的 vendorState 为准。
    -- 先给一个 3 秒的 pending，按 E 不会连发，也不会假装已经开/关了。
    if booth.state ~= 'open' then
        -- 开卖是服务端在「放下推车」那一刻自动做的，收摊之后这条路已经是终点。
        Notify('已经收摊了，回租赁点结算吧', 'primary', 4000)
        return
    end

    booth.pendingAction = 'close'
    booth.pendingUntil = now + PENDING_MS
    -- 只发一条：服务端收到 close 后自己关会话**并**推进任务。
    -- 曾经这里还发了一条 nodeComplete(booth.stepId)，而 booth.stepId 是「摆摊」那一步的 id
    -- （vendorState 是开卖时推下来的），服务端判 `Step order violation` → 红字刷屏。
    TriggerServerEvent('quest:server:vendorAction', 'close', {})
end

-- ==============================================================
-- 做热狗：G 起小游戏 → KeyMinigame(10) → 只报 faults
--
-- 客户端拿不到「我做了几份」这种结论：份额由服务端按 nonce 反查会话决定，
-- 这里能发的只有「这一次我失误了几次」。
-- ==============================================================

local cookPending = false

local function HandleCook(ped)
    if UiHasFocus() or Focus.IsActive() or OfferModalActive() then return end
    local booth = NearestBooth(GetEntityCoords(ped), OWNER_DISTANCE, true)
    if not booth or booth.state ~= 'open' then return end
    if cookPending then return end
    if (booth.raw or 0) <= 0 then return end

    cookPending = true
    TriggerServerEvent('quest:server:vendorAction', 'cook', { mode = 'start' })
    -- 服务端回 cookStart 才真的开小游戏；3 秒没回来就允许再按（服务端拒绝/超时都不会卡死）
    SetTimeout(3000, function() cookPending = false end)
end

RegisterNetEvent('quest:client:cookStart', function(payload)
    cookPending = false
    if type(payload) ~= 'table' or type(payload.nonce) ~= 'string' then return end

    local ok, result = pcall(function()
        return exports['qb-minigames']:KeyMinigame(10)
    end)
    if not ok or type(result) ~= 'table' then
        Notify('小游戏没起来（qb-minigames 不可用）', 'error', 5000)
        return
    end

    TriggerServerEvent('quest:server:vendorAction', 'cook', {
        mode = 'report',
        nonce = payload.nonce,
        faults = result.faults,
        quit = result.quit == true,
    })
end)

-- ==============================================================
-- 报价：Y 成交 / N 拒绝
-- ==============================================================

local function ResolveOffer(accept)
    -- 不查 IsNuiFocused：本服 custom-ui 的全局输入层可能持有 NUI 焦点，而报价面板
    -- 自己不需要 CEF 输入（#490）。暂停菜单期间仍然不响应，避免 Y/N 穿透。
    if type(IsPauseMenuActive) == 'function' and NativeBool(IsPauseMenuActive()) then
        return
    end
    if IsDeadPed(PlayerPedId()) then
        ClearOffer('dead')
        return
    end

    local offer = ActiveOffer
    if not offer then return end
    -- INBOUND 阶段没有面板，Y/N 不该生效（顾客还没到摊位前）。
    if not offer.arrived then return end

    -- 到点就自然消失，不替玩家成交；服务端 Tick 也会把这条报价判过期。
    if GetGameTimer() >= offer.expiresAt then
        ClearOffer('timeout')
        return
    end

    -- 先本地收起，避免连按 Y/N 对同一 offerId 发两次。
    ActiveOffer = nil
    ResolvedOffers[offer.offerId] = true
    HideOffer()

    -- #507：交易结束先登记离场（成交播短动作、拒绝播不满动作），
    -- 之后由主循环推进走位与删除。客户端没有成交回执事件，这里按玩家的
    -- 选择处理；服务端拒绝只会影响钱/库存，不会把已经在走的顾客留下。
    BeginCustomerDeparture(offer.localPed, accept and 'deal' or 'reject', offer)

    -- 唯一一条客户端 → 服务端出口：服务端按 offerId 反查会话，再判过期 / 库存 /
    -- 距离 / 归属。客户端只报“我选了哪个”，不带金额和库存结论。
    -- （#490 前这里是本地 TriggerEvent，但全仓没有任何监听者，服务端永远收不到
    -- accept/reject —— 真机表现为面板超时、库存和收入都不动。）
    TriggerServerEvent('quest:server:vendorAction',
        accept and 'accept' or 'reject', { offerId = offer.offerId })
end

-- ==============================================================
-- 玩家购买菜单
-- ==============================================================

--- 菜单里“不能买”的原因。仅用于显示和本地防误触；
--- 真正的库存/打烊/距离校验仍由服务端逐笔裁决。
local function MenuBlockReason(booth, quality)
    if booth.state ~= 'open' then return '打烊中' end
    if booth.ownerAway then return '摊主走开了' end
    if quality then
        -- 摊主记录用 stock；旁观者记录只有服务端给的「可买清单」（available）。
        local available = booth.isOwner
            and (booth.stock and (booth.stock[quality] or 0) > 0)
            or (booth.available and booth.available[quality] == true)
        if not available then return '售罄' end
    end
    return nil
end

local function ToggleBuyMenu()
    -- ALT 在菜单打开时是“关”，所以先处理它；其余情况下别的面板拿着焦点就不抢。
    if BuyMenu then
        ClearBuyMenu()
        return
    end
    if UiHasFocus() or Focus.IsActive() then return end

    local ped = PlayerPedId()
    if IsDeadPed(ped) then return end
    if NativeBool(IsPedInAnyVehicle(ped, false)) then return end

    local booth = NearestBooth(GetEntityCoords(ped), BUYER_DISTANCE, false)
    if not booth then return end
    if booth.isOwner then return end   -- 摊主不能买自己的货

    BuyMenu = {
        boothNetId = booth.boothNetId,
        selected = 1,
        openedAt = GetGameTimer(),
        lastBuyAt = 0,
        flash = nil,
        flashUntil = 0,
    }
end

--- 把“按下了某颗前台键”统一成一次查询。
--- DisableControlAction 之后 IsControlJustPressed 在不同版本上表现并不一致，
--- 所以两个入口都查一遍，避免菜单按键偶尔吞掉。
local function JustPressed(control)
    if NativeBool(IsControlJustPressed(0, control)) then return true end
    if type(IsDisabledControlJustPressed) == 'function'
        and NativeBool(IsDisabledControlJustPressed(0, control)) then
        return true
    end
    return false
end

local function SendPurchase(booth, quality)
    local reason = MenuBlockReason(booth, quality)
    local now = GetGameTimer()

    if reason then
        if BuyMenu then
            BuyMenu.flash = reason
            BuyMenu.flashUntil = now + 1500
        end
        return
    end

    -- 本地防连点只是输入节流；服务端仍要做频率/距离/库存校验。
    if BuyMenu and now - (BuyMenu.lastBuyAt or 0) < BUY_DEBOUNCE_MS then
        BuyMenu.flash = '别急，慢慢来'
        BuyMenu.flashUntil = now + 1200
        return
    end

    if BuyMenu then
        BuyMenu.lastBuyAt = now
        BuyMenu.flash = '已发出购买请求'
        BuyMenu.flashUntil = now + 1500
    end

    -- 唯一一条客户端 → 服务端事件。只发摊位与档位；金额、数量、库存由服务端算。
    TriggerServerEvent('quest:server:vendorAction', 'purchase', {
        boothNetId = booth.boothNetId,
        item = quality,
    })
end

local function DrawBuyMenu(booth, menu, now)
    -- 菜单行由 HTML 渲染；这里把「每一档」整理成它要的形状。
    -- 价格/库存仍是服务端给的那份，客户端只负责显示。
    local rows = {}
    for _, quality in ipairs(MENU_ORDER) do
        local stock = booth.stock and (booth.stock[quality] or 0) or 0
        local price = booth.prices and (booth.prices[quality] or 0) or 0
        local available = booth.isOwner and stock > 0
            or (booth.available and booth.available[quality] == true)
        local label = ({ exotic = '异域热狗', rare = '稀有热狗', common = '普通热狗' })[quality] or quality
        rows[#rows + 1] = {
            quality = quality,
            label = label,
            note = available and (booth.isOwner and ('库存 ' .. stock) or '有货') or '售罄',
            price = price > 0 and ('$' .. Money(price)) or '—',
            disabled = not available,
        }
    end

    -- 可买清单 / 单价变了也要重发（旁观者 payload 每秒更新，不能只按 selected 去重）。
    local availability = {}
    for _, row in ipairs(rows) do
        availability[#availability + 1] = ('%s:%s:%s'):format(
            row.quality, row.disabled and '0' or '1', row.price)
    end
    local sig = ('%s|%d|%s|%s'):format(tostring(menu.boothNetId), menu.selected,
        tostring(menu.flash or ''), table.concat(availability, ','))
    if sig ~= NuiMirror.menuSig then
        NuiMirror.menuSig = sig

        NuiSend({
            action = 'menu', visible = true,
            selected = menu.selected - 1,   -- HTML 里是 0 基
            rows = rows,
            sub = '上下键选择 · Enter 买 1 份 · Esc 关闭',
            foot = menu.flash or '',
        })
    end

    -- 先渲染、再抢焦点；登记是幂等的，焦点被别的资源改掉后下一帧能补回来。
    Focus.Acquire('menu')
end

-- ==============================================================
-- 键盘动作去重：CEF keydown 与 Lua 原生按键是两条路径
--
-- 同一颗键可能同时被三条路径收到：
--   * HTML 的 keydown → post('vendorKey' / 'offerAction')
--   * 游戏侧 RegisterKeyMapping / 控制号轮询 → 同一个 Lua 函数
--   * 主循环的 IsRawKeyDown 边沿轮询 → DispatchVendorAction
-- 多条都执行会双发（成交两次、菜单跳两格）。这里按“动作”做 250ms 去重：
-- 先到的那条执行，后到的丢弃。只有一条路径能到时，它照常工作。
-- ==============================================================

local LastActionAt = {}
local ACTION_DEDUPE_MS = 250

local function DispatchAction(key, handler)
    local now = GetGameTimer()
    if now - (LastActionAt[key] or -1000000) < ACTION_DEDUPE_MS then
        return false
    end
    LastActionAt[key] = now
    handler()
    return true
end

local function DispatchVendorAction(action)
    local handler
    if action == 'offer_accept' then
        handler = function() ResolveOffer(true) end
    elseif action == 'offer_reject' then
        handler = function() ResolveOffer(false) end
    elseif action == 'offer_close' then
        handler = function() ClearOffer('nui_close') end
    elseif action == 'menu_up' or action == 'menu_down' then
        handler = function()
            local menu = BuyMenu
            if not menu then return end
            local delta = action == 'menu_up' and -1 or 1
            menu.selected = menu.selected + delta
            if menu.selected < 1 then menu.selected = #MENU_ORDER end
            if menu.selected > #MENU_ORDER then menu.selected = 1 end
        end
    elseif action == 'menu_buy' then
        handler = function()
            local menu = BuyMenu
            if not menu then return end
            local booth = Booths[menu.boothNetId]
            local quality = MENU_ORDER[menu.selected]
            if booth and quality then SendPurchase(booth, quality) end
        end
    elseif action == 'menu_close' then
        handler = function() ClearBuyMenu() end
    elseif action == 'owner_interact' then
        handler = function() HandleOwnerInteract() end
    elseif action == 'owner_cook' then
        handler = function() HandleCook(PlayerPedId()) end
    end
    if not handler then return false end
    return DispatchAction(action, handler)
end

-- ==============================================================
-- 原始按键边沿（#490 的可靠路径）
--
-- 为什么不用 IsControlJustPressed：报价 / 购买菜单打开时，本服 custom-ui 的全局
-- 输入层可能拿着 NUI 焦点；此时 RegisterKeyMapping 不派发，CEF 的 keydown 也落在
-- 它自己的根文档上。IsRawKeyDown 读的是硬件按键，不经过控制映射和 NUI 焦点 ——
-- 与 custom-phone/client/core/nav.lua 的写法一致（[custom]/AGENTS.md 已知坑第 2 条）。
--
-- 轮询挂在既有主循环上（不新开 while true）：只有报价 / 购买菜单可见，或玩家距
-- 摊位 ≤ 3 m 时才读键；其余时候直接返回，不产生任何原生调用。
-- 所有动作仍汇到 DispatchVendorAction，由 DispatchAction 做 250 ms 去重。
-- ==============================================================

-- [quest-hotdog-vendor-keys] begin
-- Windows 虚拟键码（UX 规格：E/G/Y/N 不许改键）。
local VK_E = 0x45
local VK_G = 0x47
local VK_Y = 0x59
local VK_N = 0x4E
local VK_ESC = 0x1B
local VK_UP = 0x26
local VK_DOWN = 0x28
local VK_ENTER = 0x0D

--- 纯函数：原始按键 + 当前面板状态 → 动作（nil = 不派发）。
--- 状态优先级：购买菜单 > 报价 > 仅靠近摊位。
---   * 菜单：↑/↓/Enter/Esc（鼠标行点击仍走 NUI 回调）；
---   * 报价：Y/N/Esc。UX §3.7 明确“报价打开时不能做热狗/打烊”，所以 G/E 返回 nil；
---   * 仅靠近：E=开卖/收摊，G=做热狗。
---@param vk number|nil
---@param state table|nil { offerVisible:boolean, menuVisible:boolean, nearBooth:boolean }
---@return string|nil action
local function VendorKeyAction(vk, state)
    if type(vk) ~= 'number' or type(state) ~= 'table' then return nil end
    local menu = state.menuVisible == true
    local offer = state.offerVisible == true
    local near = state.nearBooth == true

    if menu then
        if vk == VK_UP then return 'menu_up' end
        if vk == VK_DOWN then return 'menu_down' end
        if vk == VK_ENTER then return 'menu_buy' end
        if vk == VK_ESC then return 'menu_close' end
        return nil
    end
    if offer then
        if vk == VK_Y then return 'offer_accept' end
        if vk == VK_N then return 'offer_reject' end
        if vk == VK_ESC then return 'offer_close' end
        return nil
    end
    if near then
        if vk == VK_E then return 'owner_interact' end
        if vk == VK_G then return 'owner_cook' end
    end
    return nil
end
-- [quest-hotdog-vendor-keys] end

local RAW_KEYS = { VK_E, VK_G, VK_Y, VK_N, VK_ESC, VK_UP, VK_DOWN, VK_ENTER }
local RawPrev = {}
local RawArmed = false

--- 主循环每轮调用一次。state = { offerVisible, menuVisible, nearBooth }。
local function PollVendorKeys(state)
    if type(state) ~= 'table' then return end
    local active = state.offerVisible == true or state.menuVisible == true
        or state.nearBooth == true
    if not active then
        RawPrev = {}
        RawArmed = false
        return
    end

    -- 暂停菜单期间不派发：原始按键绕过控制映射，必须自己挡。
    if type(IsPauseMenuActive) == 'function' and NativeBool(IsPauseMenuActive()) then
        RawPrev = {}
        RawArmed = false
        return
    end

    -- 首帧只记基线：避免面板出现前就按住的键被补发一次。
    if not RawArmed then
        for index = 1, #RAW_KEYS do
            local vk = RAW_KEYS[index]
            RawPrev[vk] = IsRawKeyDown ~= nil and IsRawKeyDown(vk) == true or false
        end
        RawArmed = true
        return
    end

    for index = 1, #RAW_KEYS do
        local vk = RAW_KEYS[index]
        local down = IsRawKeyDown ~= nil and IsRawKeyDown(vk) == true or false
        if down and not RawPrev[vk] then
            local action = VendorKeyAction(vk, state)
            if action then
                DispatchVendorAction(action)
            end
        end
        RawPrev[vk] = down
    end
end

local function UpdateBuyMenu(pedCoords, now)
    local menu = BuyMenu
    if not menu then return end

    local booth = Booths[menu.boothNetId]
    if not booth or booth.isOwner or not booth.coords then
        ClearBuyMenu()
        return
    end
    if #(pedCoords - booth.coords) > BUYER_DISTANCE then
        ClearBuyMenu()
        return
    end

    -- 菜单打开时把前台键从游戏手里拿回来，避免上下键/Enter 触发别的 UI。
    -- 不改变任何权限，只是输入优先级。
    DisableControlAction(0, CONTROL_FRONTEND_UP, true)
    DisableControlAction(0, CONTROL_FRONTEND_DOWN, true)
    DisableControlAction(0, CONTROL_FRONTEND_ACCEPT, true)
    DisableControlAction(0, CONTROL_FRONTEND_CANCEL, true)
    DisableControlAction(0, CONTROL_FRONTEND_CANCEL2, true)

    if JustPressed(CONTROL_FRONTEND_UP) then
        DispatchVendorAction('menu_up')
    elseif JustPressed(CONTROL_FRONTEND_DOWN) then
        DispatchVendorAction('menu_down')
    end

    if JustPressed(CONTROL_FRONTEND_ACCEPT) then
        DispatchVendorAction('menu_buy')
    elseif JustPressed(CONTROL_FRONTEND_CANCEL) or JustPressed(CONTROL_FRONTEND_CANCEL2) then
        DispatchVendorAction('menu_close')
        -- CEF keydown 可能已经先一步关了菜单；别拿旧 table 再把它画回来。
        if not BuyMenu then return end
    end

    if not BuyMenu then return end
    DrawBuyMenu(booth, menu, now)
end

-- ==============================================================
-- 绘制：报价面板 + 顾客 3D + 摊主状态条 + 买家提示
-- ==============================================================

local function DrawOffer(now)
    -- 参数保留：调用点还在传 now（报价倒计时由 HTML 自己跑）
    PushOffer()
end

local function DrawOwnerStatus(booth, now)
    PushStatus(booth, now)
end

local function DrawBuyerPrompt(booth)
    PushBuyerHint(booth)
end

--- 刚出现的 INBOUND_NO_COLLISION_MS 内，每帧续期「不与玩家碰撞」。
--- SetEntityNoCollisionEntity 的第三参是 thisFrameOnly，所以不能只调一次；
--- 主循环在 ActiveOffer 期间本来就是逐帧的，复用它，不新开轮询循环。
local function SustainInboundNoCollision(now)
    local offer = ActiveOffer
    local untilMs = offer and offer.noCollisionUntil
    if not untilMs then return end
    if now >= untilMs then
        offer.noCollisionUntil = nil
        return
    end

    local ped = offer.localPed
    if ped and NativeBool(DoesEntityExist(ped)) then
        pcall(function() SetEntityNoCollisionEntity(ped, PlayerPedId(), true) end)
    end
end

-- ==============================================================
-- 主线程：只在有摊位/报价/菜单时醒着
-- ==============================================================

CreateThread(function()
    while true do
        local boothCount = 0
        for _ in pairs(Booths) do boothCount = boothCount + 1 end
        local departingCount = 0
        for _ in pairs(DepartingCustomers) do departingCount = departingCount + 1 end

        local sleep = WAIT_IDLE
        if ActiveOffer or BuyMenu then
            sleep = WAIT_NEAR
        elseif boothCount > 0 then
            sleep = WAIT_FAR
        end
        -- 有人还在离场：250 ms 推进一次（走位本身是 native 任务）。
        if departingCount > 0 and sleep > WAIT_DEPART then
            sleep = WAIT_DEPART
        end

        local now = GetGameTimer()
        local ped = PlayerPedId()
        local pedCoords = GetEntityCoords(ped)
        local dead = IsDeadPed(ped)

        -- 死亡时焦点必须立刻释放（vendor_focus 自己也有一条 250ms 的兜底轮询，
        -- 这里多一条是为了同一帧就把面板收掉，不让玩家复活后看到“点不动的面板”）。
        if dead and Focus.IsActive() then
            Focus.ReleaseAll('dead')
        end

        -- 旁观者记录没有服务端更新来源之后（离开广播半径），必须清掉。
        PruneBystanderBooths(pedCoords)

        -- #507：离场状态机复用这条主循环（不新开 while true）：
        -- 动作结束 → 走位；到达或 15 s 超时 → 删 ped。
        UpdateDepartingCustomers(now)

        -- 报价到 0 自动消失；不替玩家成交（服务端 Tick 也会判过期）。
        if ActiveOffer and (dead or now >= ActiveOffer.expiresAt) then
            ClearOffer(dead and 'dead' or 'timeout')
        end
        if BuyMenu and dead then
            ClearBuyMenu()
        end

        -- #490：报价 / 菜单 / 距摊位 ≤ 3 m 时才轮询原始按键。
        -- 放在绘制之前，菜单导航和 Y/N 在同一帧就能生效，不用再等一帧。
        -- 这不是新轮询：复用本主循环，inactive 时直接返回、不调任何原生。
        local keyState = {
            offerVisible = ActiveOffer ~= nil and ActiveOffer.arrived == true,
            menuVisible = BuyMenu ~= nil,
            nearBooth = false,
        }
        for _, booth in pairs(Booths) do
            if booth.coords and #(pedCoords - booth.coords) <= KEY_POLL_DISTANCE then
                keyState.nearBooth = true
                break
            end
        end
        PollVendorKeys(keyState)
        if keyState.nearBooth and not dead then sleep = WAIT_NEAR end

        if ActiveOffer then
            SustainInboundNoCollision(now)
            DrawOffer(now)
        end

        if BuyMenu then
            UpdateBuyMenu(pedCoords, now)
        end

        if boothCount == 0 then HideStatus(); HideBuyerHint() end
        if boothCount > 0 and not dead then
            local own = NearestBooth(pedCoords, OWNER_DISTANCE, true)
            if own then
                -- pending 超时还没有新状态：恢复提示，允许玩家再按一次。
                if own.pendingUntil and now >= own.pendingUntil then
                    own.pendingAction = nil
                    own.pendingUntil = nil
                end
                DrawOwnerStatus(own, now)
                if not ActiveOffer and not BuyMenu then
                    sleep = WAIT_NEAR
                end
            else
                HideStatus()
                local other = NearestBooth(pedCoords, BUYER_DISTANCE, false)
                if other then
                    if not BuyMenu then
                        DrawBuyerPrompt(other)
                    end
                    if not ActiveOffer and not BuyMenu then
                        sleep = WAIT_NEAR
                    end
                else
                    HideBuyerHint()
                end
            end
        end

        Wait(sleep)
    end
end)

-- ==============================================================
-- 键位
--
-- 为什么用 RegisterKeyMapping 而不是每帧 IsControlJustPressed(0, 38)：
--   E / ALT 在别的资源里已经有绑定（qb-doorlock、qb-target），按键映射至少
--   允许玩家在设置里改键。菜单导航同时支持 CEF keydown（上下/Enter/Esc）与
--   原生控制号；这些路径和 #490 的 IsRawKeyDown 轮询都汇到 DispatchVendorAction，
--   由 DispatchAction 做 250ms 去重，不会双发。
-- ==============================================================

RegisterCommand('quest_hotdog_vendor_interact', function()
    DispatchVendorAction('owner_interact')
end, false)
RegisterKeyMapping('quest_hotdog_vendor_interact', '热狗摊 · 开卖/收摊', 'keyboard', 'E')

RegisterCommand('quest_hotdog_vendor_cook', function()
    DispatchVendorAction('owner_cook')
end, false)
RegisterKeyMapping('quest_hotdog_vendor_cook', '热狗摊 · 做热狗', 'keyboard', 'G')

RegisterCommand('quest_hotdog_vendor_accept', function()
    DispatchVendorAction('offer_accept')
end, false)
RegisterKeyMapping('quest_hotdog_vendor_accept', '热狗摊 · 成交', 'keyboard', 'Y')

RegisterCommand('quest_hotdog_vendor_decline', function()
    DispatchVendorAction('offer_reject')
end, false)
RegisterKeyMapping('quest_hotdog_vendor_decline', '热狗摊 · 拒绝', 'keyboard', 'N')

RegisterCommand('quest_hotdog_vendor_menu', function()
    ToggleBuyMenu()
end, false)
RegisterKeyMapping('quest_hotdog_vendor_menu', '热狗摊 · 购买菜单', 'keyboard', 'LMENU')

-- ==============================================================
-- 任务结束清理
--
-- 这里用 AddEventHandler 挂**已经存在的**任务事件（client/main.lua 已经
-- RegisterNetEvent 过），不新增任何下行 net event。契约要求本文件只
-- RegisterNetEvent 两条 vendor 事件，所以不能自己再 RegisterNetEvent 一次。
-- ==============================================================

local function HandleQuestEnd(data, reason)
    local questId = nil
    if type(data) == 'table' then
        questId = data.quest_id or data.questId
    end
    if type(questId) ~= 'string' or questId == '' then
        questId = nil
    end
    CleanupQuest(questId, reason)
end

if Config and Config.Quest and Config.Quest.Events then
    AddEventHandler(Config.Quest.Events.QUEST_COMPLETED, function(data)
        HandleQuestEnd(data, 'completed')
    end)
    AddEventHandler(Config.Quest.Events.QUEST_FAILED, function(data)
        HandleQuestEnd(data, 'failed')
    end)
    AddEventHandler(Config.Quest.Events.QUEST_ABANDONED, function(data)
        HandleQuestEnd(data, 'abandoned')
    end)
end

-- 资源停止：客户端实体不删会一直留在世界里；面板/菜单也必须在重载前收掉。
AddEventHandler('onResourceStop', function(resourceName)
    if resourceName ~= GetCurrentResourceName() then return end
    CleanupQuest(nil, 'resourceStop')
end)

print('[quest-hotdog-vendor] 🌭 S4 客户端已就绪：状态条 / 报价面板 / 购买菜单 / 清理')

-- ==============================================================
-- NUI 回调：按钮点击（HTML 里的 [Y]成交 / [N]拒绝 / 行点击）
--
-- 注意 cb 在本 build 可能是可调用表，**不要**写 `if type(cb) ~= 'function'`
-- 那种守卫会静默丢掉每一次应答（[custom] AGENTS.md 里记着这条）。
-- ==============================================================

RegisterNUICallback('offerAction', function(data, cb)
    local action = type(data) == 'table' and data.action or nil
    if action == 'accept' then
        DispatchVendorAction('offer_accept')
    elseif action == 'reject' then
        DispatchVendorAction('offer_reject')
    end
    cb({ ok = true })
end)

--- HTML keydown 的入口：Y/N、上下、Enter、Esc 都走同一套去重。
RegisterNUICallback('vendorKey', function(data, cb)
    local action = type(data) == 'table' and data.action or nil
    if type(action) == 'string' and action ~= '' then
        DispatchVendorAction(action)
    end
    cb({ ok = true })
end)

RegisterNUICallback('buyRow', function(data, cb)
    local index = type(data) == 'table' and tonumber(data.index) or nil
    local menu = BuyMenu
    if menu and index then
        local quality = MENU_ORDER[index + 1]
        local booth = Booths[menu.boothNetId]
        if quality and booth then
            -- 与 Enter（menu_buy）共用一个去重键：鼠标点完再按 Enter 不会买两份。
            DispatchAction('menu_buy', function() SendPurchase(booth, quality) end)
        end
    end
    cb({ ok = true })
end)
