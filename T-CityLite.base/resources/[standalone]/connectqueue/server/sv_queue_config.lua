Config = {}

-- priority list can be any identifier. (hex steamid, steamid32, ip) Integer = power over other people with priority
-- a lot of the steamid converting websites are broken rn and give you the wrong steamid. I use https://steamid.xyz/ with no problems.
-- you can also give priority through the API, read the examples/readme.
-- T-City：留空。模板里的 `STEAM_0:1:0000####` 是示例值，照抄等于给陌生人提权。
-- 要加人时按 `["license:<...>"] = 10` 的形式写，并在 CHANGELOG 记一笔。
Config.Priority = {
}

-- require people to run steam
Config.RequireSteam = false

-- "whitelist" only server
Config.PriorityOnly = false

-- disables hardcap, should keep this true
Config.DisableHardCap = true

-- will remove players from connecting if they don't load within: __ seconds; May need to increase this if you have a lot of downloads.
-- i have yet to find an easy way to determine whether they are still connecting and downloading content or are hanging in the loadscreen.
-- This may cause session provider errors if it is too low because the removed player may still be connecting, and will let the next person through...
-- even if the server is full. 10 minutes should be enough
-- T-City：resources 662MB（[qb] 373M + [defaultmaps] 220M），国内首进 10 分钟可能不够 → 900s。
Config.ConnectTimeOut = 900

-- will remove players from queue if the server doesn't recieve a message from them within: __ seconds
Config.QueueTimeOut = 90

-- will give players temporary priority when they disconnect and when they start loading in
Config.EnableGrace = false

-- how much priority power grace time will give
Config.GracePower = 5

-- how long grace time lasts in seconds
Config.GraceTime = 480

Config.AntiSpam = false
Config.AntiSpamTimer = 30
Config.PleaseWait = "Please wait %f seconds. The connection will start automatically!"

-- on resource start, players can join the queue but will not let them join for __ milliseconds
-- this will let the queue settle and lets other resources finish initializing
Config.JoinDelay = 30000

-- will show how many people have temporary priority in the connection message
Config.ShowTemp = false

-- simple localization
-- T-City：对外是中文服，队列提示也走中文；emoji 仍用 \x 转义，避免文件编码被改坏。
Config.Language = {
    joining = "\xF0\x9F\x8E\x89 正在进入服务器…",
    connecting = "\xE2\x8F\xB3 正在连接…",
    idrr = "\xE2\x9D\x97[队列] 读不到你的身份标识，请重启 FiveM 后再试",
    err = "\xE2\x9D\x97[队列] 出错了",
    pos = "\xF0\x9F\x90\x8C 你在队列第 %d/%d 位 \xF0\x9F\x95\x9C%s",
    connectingerr = "\xE2\x9D\x97[队列] 加入连接列表失败",
    timedout = "\xE2\x9D\x97[队列] 连接超时，请重新连接",
    wlonly = "\xE2\x9D\x97[队列] 本服当前只允许白名单进入",
    steam = "\xE2\x9D\x97[队列] 需要先运行 Steam 才能进入"
}
