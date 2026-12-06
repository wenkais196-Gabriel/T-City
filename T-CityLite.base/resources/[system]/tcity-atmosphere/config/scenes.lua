--[[
  tcity-atmosphere — Scene → Track mapping
  Extensible: add a new row to register a new scene.
  Third-party plugins: call Bus.Plugin.Publish('atmosphere:scene_change', {source=src, scene='...'})
--]]
return {
    ['default']  = {
        -- 2026-12 冬季季：WINTER SUITE 六首（纯器乐、无人声、与旧 5 首同一母带口径）。
        -- 换季只改这里；旧三首 dusk_prelude / city_lights_pulse / last_call_reprise
        -- 仍被 respawn / complete 与 qb-loading 播放列表引用，文件必须留在 assets/audio。
        trackPool  = {
            'late_night_kitchen_light',
            'midnight_window_light',
            'snow_against_the_glass',
            'the_cold_perimeter',
            'the_thaw',
            'umbrella_for_one',
        },
        volume     = 0.08,
        loop       = false,
        fadeInMs   = 3000,
        silenceMin = 480,   -- 8 minutes silence between tracks
        silenceMax = 900,   -- 15 minutes max silence
        trackDuration = 165, -- 必须 ≥ 池内最长曲目（midnight_window_light 158s），
                             -- 小于实际长度时短静默配置会叠曲
    },
    ['silent']   = { track = nil,                    volume = 0,    loop = false, fadeInMs = 500  },
    ['chase']    = { track = 'concrete_shadows',     volume = 0.15, loop = true,  fadeInMs = 800  },
    ['danger']   = { track = 'glass_and_bone',        volume = 0.12, loop = true,  fadeInMs = 1500 },
    ['respawn']  = { track = 'dusk_prelude',          volume = 0.10, loop = false, fadeInMs = 2000 },
    ['complete'] = { track = 'last_call_reprise',     volume = 0.10, loop = false, fadeInMs = 1500 },
}
