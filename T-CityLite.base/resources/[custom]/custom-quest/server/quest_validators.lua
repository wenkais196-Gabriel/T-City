-- quest_validators.lua — 自定义步骤校验器注册系统
--
-- 外部脚本可注册自定义校验器，用于 script_trigger / validator 类型步骤
-- 校验器接收 (source, stepData, questData) → 返回 (boolean, string)

QuestValidators = QuestValidators or {}

-- 已注册的校验器: validator_id → function
QuestValidators._validators = {}

--- 注册校验器
---@param validatorId string
---@param validatorFn function function(source, stepData, questData) → boolean, string
---@return boolean success
---@return string|nil error
function QuestValidators.Register(validatorId, validatorFn)
    if not validatorId or type(validatorId) ~= 'string' then
        return false, 'Invalid validator ID'
    end

    if type(validatorFn) ~= 'function' then
        return false, 'Validator must be a function'
    end

    if QuestValidators._validators[validatorId] then
        return false, ('Validator already registered: %s'):format(validatorId)
    end

    QuestValidators._validators[validatorId] = validatorFn
    print(('[quest-validators] 🔧 Validator registered: %s'):format(validatorId))
    return true, nil
end

-- 失败处理器（可选）：校验器返回码只给日志/测试用，玩家侧文案由业务自己负责。
-- 例如公交站点：dwell_not_met →「还没停稳 3 秒（或车速过快）」，3 s 后自动消失。
QuestValidators._failureHandlers = QuestValidators._failureHandlers or {}

--- 注册某个校验器的失败展示处理器。
--- handler(source, message) → boolean（true = 已处理，调用方不要再把原始 code 发给玩家）。
---@param validatorId string
---@param handler function
---@return boolean success
---@return string|nil error
function QuestValidators.RegisterFailureHandler(validatorId, handler)
    if not validatorId or type(validatorId) ~= 'string' then
        return false, 'Invalid validator ID'
    end
    if type(handler) ~= 'function' then
        return false, 'Failure handler must be a function'
    end
    QuestValidators._failureHandlers[validatorId] = handler
    return true, nil
end

--- 调用失败处理器；没有注册或处理器抛错时返回 false（走原有玩家文案）。
---@param validatorId string
---@param source number
---@param message string
---@return boolean handled
function QuestValidators.HandleFailure(validatorId, source, message)
    local handler = QuestValidators._failureHandlers[validatorId]
    if type(handler) ~= 'function' then return false end
    local ok, handled = pcall(handler, source, message)
    return ok and handled == true
end

--- 执行校验器
---@param validatorId string
---@param source number
---@param stepData table
---@param questData table
---@return boolean passed
---@return string message
function QuestValidators.Run(validatorId, source, stepData, questData)
    local fn = QuestValidators._validators[validatorId]
    if not fn then
        return false, ('Validator not found: %s'):format(validatorId)
    end

    -- 必须同时接住第二返回值：只写 `local ok, result` 会把拒绝原因（wrong_job /
    -- too_far / no_player_coords …）全压成 'failed'，玩家和日志两侧都失去可诊断性。
    local ok, passed, message = pcall(fn, source, stepData, questData)
    if not ok then
        return false, ('Validator error: %s'):format(tostring(passed))
    end

    -- 校验器应返回 (boolean, string)
    if type(passed) ~= 'boolean' then
        return false, 'Validator returned unexpected type'
    end

    return passed, message or (passed and 'passed' or 'failed')
end

print('[quest-validators] ✅ 校验器注册系统已加载')