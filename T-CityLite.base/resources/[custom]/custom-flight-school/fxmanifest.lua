-- fxmanifest.lua — custom-flight-school（S9b / #653）
--
-- 考试规则只有一份：`@core-identity/config/exam.lua` 先加载，定义 Config.Exam；
-- 本资源的 config.lua 只放航校坐标/教练机/报名费，不再复制检查点与降落规则。
-- 服务端权威：采样、通过/失败、发照都在 server/main.lua；client 只画标记与 HUD。

fx_version 'cerulean'
game 'gta5'
lua54 'yes'

author 'T-City Lite'
description 'LSIA flight school: pilot exam session, training aircraft, checkpoints and HUD.'
version '0.1.0'

shared_scripts {
    -- 从 core-identity 读规则（依赖保证资源存在；加载顺序在本地 config 之前）。
    '@core-identity/config/exam.lua',
    'config.lua',
}

server_scripts {
    'server/main.lua',
}

client_scripts {
    -- 客户端共享助手（错误上行/基础工具）；必须排在业务脚本之前。
    '@core-framework/client/shared.lua',
    'client/main.lua',
}

dependencies {
    'qb-core',
    'core-framework',
    'core-identity',
    'custom-certificates',
}
