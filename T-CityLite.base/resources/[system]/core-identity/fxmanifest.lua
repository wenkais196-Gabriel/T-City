-- fxmanifest.lua — core-identity（S1 / #539，S2 / #540）
--
-- 统一身份真相：identity_office / identity_qualification / authority_audit。
-- S2 增加动词化判定（can.lua / config/policy.lua）与影子探针（shadow.lua）；
-- 默认 identity_authority_mode=shadow，旧判定仍决定结果。没有 client 脚本、没有 net event。
-- 加载顺序与 server_scripts 一致：identity.lua / can.lua 必须是纯函数（探针直接加载）。

fx_version 'cerulean'
game 'gta5'
lua54 'yes'
author 'T-City Lite'
description 'S1 identity authority + S3 org entities: office/qualification/audit/org tables, legacy backfill, metadata.identity projection.'
version '0.2.0'

server_scripts {
    '@core-framework/bus.lua',
    '@oxmysql/lib/MySQL.lua',
    '@core-framework/server/db.lua',
    'config.lua',
    'config/policy.lua',
    'config/orgs.lua',
    'server/identity.lua',
    'server/can.lua',
    'server/org.lua',
    'server/projection.lua',
    'server/reconcile.lua',
    'server/shadow.lua',
    'server/main.lua',
    'server/commands.lua',
    'server/org_commands.lua',
}

dependencies {
    'qb-core',
    'core-framework',
    'oxmysql',
}
