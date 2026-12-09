-- fxmanifest.lua — core-identity（S1 / #539，S2 / #540，S3 / #541，S4b / #542，S6 / #544）
--
-- 统一身份真相：identity_office / identity_qualification / authority_audit。
-- S2 增加动词化判定（can.lua / config/policy.lua）与影子探针（shadow.lua）；
-- S3 增加组织实体（org.lua）；S4b 增加资质生命周期（qualification.lua）并让投影
-- 派生 metadata.licences / metadata.cert_status；S6 增加公职 office
-- （config/agencies.lua + office.lua）、duty 缓存与投影 metadata.identity.office。
-- 默认 identity_authority_mode=shadow，旧判定仍决定结果。没有 client 脚本、没有 net event。
-- 加载顺序与 server_scripts 一致：identity.lua / can.lua / qualification.lua /
-- office.lua 的上半部分必须是纯函数（探针直接加载）。

fx_version 'cerulean'
game 'gta5'
lua54 'yes'
author 'T-City Lite'
description 'Identity authority: office/qualification/audit/org tables, legacy backfill, qualification lifecycle, metadata projection.'
version '0.4.0'

server_scripts {
    '@core-framework/bus.lua',
    '@oxmysql/lib/MySQL.lua',
    '@core-framework/server/db.lua',
    'config.lua',
    'config/agencies.lua',
    'config/policy.lua',
    'config/orgs.lua',
    'server/identity.lua',
    'server/can.lua',
    'server/org.lua',
    'server/qualification.lua',
    'server/skill_gate.lua',
    -- S6：office 依赖 org.lua 的成员桥，必须在 projection/main 之前加载
    'server/office.lua',
    'server/projection.lua',
    'server/reconcile.lua',
    'server/shadow.lua',
    'server/qualification_commands.lua',
    'server/office_commands.lua',
    'server/main.lua',
    'server/commands.lua',
    'server/org_commands.lua',
}

dependencies {
    'qb-core',
    'core-framework',
    'oxmysql',
}
