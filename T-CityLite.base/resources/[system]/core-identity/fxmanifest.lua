-- fxmanifest.lua — core-identity（S1 / #539）
--
-- 统一身份真相：identity_office / identity_qualification / authority_audit。
-- S1 只写不判，identity_authority_mode 默认 off；没有 client 脚本、没有 net event。
-- 加载顺序与 server_scripts 一致：identity.lua 必须是纯函数（探针直接加载）。

fx_version 'cerulean'
game 'gta5'
lua54 'yes'
author 'T-City Lite'
description 'S1 identity authority: office/qualification/audit tables, legacy backfill, metadata.identity projection.'
version '0.1.0'

server_scripts {
    '@core-framework/bus.lua',
    '@oxmysql/lib/MySQL.lua',
    '@core-framework/server/db.lua',
    'config.lua',
    'server/identity.lua',
    'server/projection.lua',
    'server/reconcile.lua',
    'server/main.lua',
    'server/commands.lua',
}

dependencies {
    'qb-core',
    'core-framework',
    'oxmysql',
}
