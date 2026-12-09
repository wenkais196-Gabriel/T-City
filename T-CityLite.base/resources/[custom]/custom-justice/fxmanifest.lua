fx_version 'cerulean'
game 'gta5'
lua54 'yes'
author 'T-City Lite'
description 'Justice system — arrest, lawyer, trial, prison ecosystem'
version '1.0.0'

shared_scripts { 'config.lua' }
server_scripts {
    '@oxmysql/lib/MySQL.lua',
    '@core-framework/server/db.lua',
    '@core-framework/bus.lua',
    'server/main.lua',
    'server/sentence.lua',
    -- S7：Can()/审计适配层必须在 arrest/trial 之前加载
    'server/identity_gate.lua',
    'server/arrest.lua',
    'server/trial.lua',
    'server/prison.lua',
}
client_scripts {     -- 客户端共享助手（加载期包含，零调用开销；必须排在其它 client 脚本之前）
    '@core-framework/client/shared.lua',
'client/main.lua' }

dependencies {
    'oxmysql', 'qb-core', 'qb-menu', 'qb-target', 'core-framework',
    'custom-police', 'qb-prison', 'custom-career',
    'production-freeze', 'core-identity',
}
