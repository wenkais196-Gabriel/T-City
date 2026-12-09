-- fxmanifest.lua — core-identity（S1 / #539，S2 / #540，S3 / #541，S4b / #542，S6 / #544，S7 / #545，S9a / #653）
--
-- 统一身份真相：identity_office / identity_qualification / authority_audit。
-- S2 增加动词化判定（can.lua / config/policy.lua）与影子探针（shadow.lua）；
-- S3 增加组织实体（org.lua）；S4b 增加资质生命周期（qualification.lua）并让投影
-- 派生 metadata.licences / metadata.cert_status；S6 增加公职 office
-- （config/agencies.lua + office.lua）、duty 缓存与投影 metadata.identity.office。
-- S7 增加法律/行政/财政分支（config/legal.lua、administration.lua、treasury.lua）
-- 与法律动作审计（server/legal.lua）。S9a 增加飞行员首次发照考试的服务端基础
-- （config/exam.lua + server/exam.lua；convar pilot_exam_required 默认 0）。
-- 默认 identity_authority_mode=shadow；S6 的五个 police verb 与 S7 的 verb 由 Can()
-- 直接决定。没有 client 脚本、没有 net event。
-- 加载顺序与 server_scripts 一致：identity.lua / exam.lua / can.lua /
-- qualification.lua / office.lua 的上半部分必须是纯函数（探针直接加载）；
-- exam.lua 必须在 qualification.lua 之前，Grant 闸门才能拿到 IdentityExam。

fx_version 'cerulean'
game 'gta5'
lua54 'yes'
author 'T-City Lite'
description 'Identity authority: office/qualification/audit/org tables, legacy backfill, legal/administration/treasury verbs, metadata projection.'
version '0.6.0'

server_scripts {
    '@core-framework/bus.lua',
    '@oxmysql/lib/MySQL.lua',
    '@core-framework/server/db.lua',
    'config.lua',
    'config/agencies.lua',
    -- S7：追加 Config.Agencies（court/da/city/treasury）与 Config.Budget
    'config/legal.lua',
    'config/administration.lua',
    'config/treasury.lua',
    'config/policy.lua',
    'config/orgs.lua',
    -- S9a：首次 air.fixed 发照的考试规则；必须在 qualification.lua 之前加载。
    'config/exam.lua',
    'server/identity.lua',
    'server/exam.lua',
    'server/can.lua',
    'server/org.lua',
    'server/qualification.lua',
    'server/skill_gate.lua',
    -- S6：office 依赖 org.lua 的成员桥，必须在 projection/main 之前加载
    'server/office.lua',
    -- S7：法律动作审计 / 市长预算 / 财政监管（依赖 can + office）
    'server/legal.lua',
    'server/administration.lua',
    'server/treasury.lua',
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
