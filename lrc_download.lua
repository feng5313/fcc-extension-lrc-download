-- ============================================================================
-- lrc_download.lua — fcc 歌词下载脚本 (LuaJIT)
-- 歌词下载功能（含"下载歌词"菜单项注册）
-- 中文优先从网易云音乐和QQ音乐下载歌词
-- API 参考: foo_openlyrics (github.com/jacquesh/foo_openlyrics)
--
-- 功能:
--   1. 注册"下载歌词"菜单项（i18n，仅音乐文件可见）
--   2. 优先从网易云音乐搜索+下载歌词
--   3. 其次从QQ音乐搜索+下载歌词
--   4. 将歌词保存为同名 .lrc 文件，并刷新歌词显示
--   5. 提供 fcc.download_lyrics(path) 手动触发函数
--   6. 全程异步下载（fcc.async 协程 + http_*_async，
--      网络期间 Lua state 空闲，UI 零卡顿）
-- ============================================================================

local fcc = fcc  -- 全局 fcc 模块

-- ---------------------------------------------------------------------------
-- i18n: register translations at load time
-- Keys are Chinese (serves as fallback). Values are per-language.
-- ---------------------------------------------------------------------------
local function regI18n()
    local langs = {
        en_US = {
            ["歌词已下载"] = "Lyrics downloaded",
            ["未找到歌词"] = "No lyrics found",
            ["下载歌词"] = "Download Lyrics",
        },
        ja_JP = {
            ["歌词已下载"] = "歌詞をダウンロードしました",
            ["未找到歌词"] = "歌詞が見つかりません",
            ["下载歌词"] = "歌詞をダウンロード",
        },
        fr_FR = {
            ["歌词已下载"] = "Paroles téléchargées",
            ["未找到歌词"] = "Paroles introuvables",
            -- 与 C++ i18n.cpp 词条值保持一致（setTranslation 会覆盖）
            ["下载歌词"] = "Télécharger paroles",
        },
        de_DE = {
            ["歌词已下载"] = "Songtext heruntergeladen",
            ["未找到歌词"] = "Kein Songtext gefunden",
            ["下载歌词"] = "Liedtext herunterladen",
        },
        es_ES = {
            ["歌词已下载"] = "Letras descargadas",
            ["未找到歌词"] = "No se encontraron letras",
            ["下载歌词"] = "Descargar letra",
        },
    }
    for lang, entries in pairs(langs) do
        for key, val in pairs(entries) do
            fcc.add_translation(lang, key, val)
        end
    end
end

local function tr(key) return fcc.tr(key) end

-- ---------------------------------------------------------------------------
-- 工具函数
-- ---------------------------------------------------------------------------

-- 从文件路径提取文件名（不含扩展名）
local function get_basename(path)
    -- 处理 / 和 \
    local name = path
    local pos = name:match("^.+[/\\](.+)$")
    if pos then name = pos end
    -- 去掉扩展名
    name = name:gsub("%.[^.]+$", "")
    return name
end

-- 从文件路径提取目录（带尾部斜杠）
local function get_dir(path)
    local dir = path:match("^(.+[/\\]).+$")
    return dir or ""
end

-- 从文件路径获取 LRC 文件路径
local function get_lrc_path(music_path)
    return music_path:gsub("%.[^.]+$", "") .. ".lrc"
end

-- 尝试从文件名提取歌手和标题
-- 返回候选列表: {{artist=, title=, source=}, ...} 按优先级排序
local function parse_artist_title(filepath)
    local candidates = {}

    -- 策略1: 优先从 tag 读取歌名和歌手（最准确）
    if fcc.read_music_tags then
        local tag_title, tag_artist = fcc.read_music_tags(filepath)
        if tag_title and tag_title ~= "" then
            candidates[#candidates + 1] = {
                artist = tag_artist or "",
                title = tag_title,
                source = "tag"
            }
        end
    end

    -- 策略2-4: 从文件名解析
    local name = get_basename(filepath)

    -- 策略2: "Artist - Title" 格式
    local a, t = name:match("^(.+)%s*-%s*(.+)$")
    if a and t then
        local artist_clean = a:match("^%s*(.-)%s*$")
        local title_clean = t:match("^%s*(.-)%s*$")
        -- 避免与 tag 结果重复
        local dup = false
        for _, c in ipairs(candidates) do
            if c.title == title_clean and c.artist == artist_clean then dup = true break end
        end
        if not dup then
            candidates[#candidates + 1] = {
                artist = artist_clean,
                title = title_clean,
                source = "filename"
            }
        end
        -- 策略3: 交换位置 "Title - Artist" 也可尝试
        local dup2 = false
        for _, c in ipairs(candidates) do
            if c.title == artist_clean and c.artist == title_clean then dup2 = true break end
        end
        if not dup2 then
            candidates[#candidates + 1] = {
                artist = title_clean,
                title = artist_clean,
                source = "filename_swapped"
            }
        end
    else
        -- 策略4: 无法分割，用整个文件名作为标题
        local dup = false
        for _, c in ipairs(candidates) do
            if c.title == name then dup = true break end
        end
        if not dup then
            candidates[#candidates + 1] = {
                artist = "",
                title = name,
                source = "filename_only"
            }
        end
    end

    return candidates
end

-- 检查字符串是否包含 CJK 字符（用于判断是否中文）
local function has_cjk(s)
    if not s then return false end
    -- CJK Unicode range: U+4E00 - U+9FFF (基本汉字), UTF-8: \xE4-\xE9开头
    return s:match("[\228-\233]") ~= nil
end

-- 音乐文件扩展名表（与 C++ image_list.cpp musicExtensions 保持一致）
local MUSIC_EXTS = {
    mp3=true, flac=true, wav=true, ogg=true, oga=true, m4a=true,
    aac=true, opus=true, wma=true, ape=true, mka=true, aiff=true,
    aif=true, amr=true, mid=true, midi=true, ac3=true, dts=true,
    alac=true, caf=true, cue=true,
}

-- 判断路径是否为音乐文件（供菜单可见性判断）
local function is_music_path(path)
    if not path or path == "" then return false end
    local ext = path:match("%.(%w+)$")
    if not ext then return false end
    return MUSIC_EXTS[ext:lower()] == true
end

-- ---------------------------------------------------------------------------
-- 网易云音乐歌词下载
-- API 参考: foo_openlyrics/src/sources/netease.cpp
-- ---------------------------------------------------------------------------

local NetEase = {}

function NetEase.search(artist, title)
    -- POST https://music.163.com/api/search/get?s={artist}+{title}&type=1&offset=0&sub=false&limit=5
    local query = fcc.url_encode(artist .. " " .. title)
    local url = "https://music.163.com/api/search/get?s=" .. query
                .. "&type=1&offset=0&sub=false&limit=5"

    local headers = {
        ["Referer"] = "https://music.163.com",
        ["Cookie"] = "appver=2.0.2",
        ["X-Real-IP"] = "202.96.0.0",
        ["Content-Type"] = "application/x-www-form-urlencoded",
    }

    -- 异步HTTP — 协程在此yield，网络在专用HTTP线程执行，
    -- Lua state空闲 → 渲染线程不被阻塞，UI零卡顿
    local body, err = fcc.http_post_async(url, "", headers)
    if not body then return nil end

    local data = fcc.json_decode(body)
    if not data or type(data) ~= "table" then return nil end

    local result = data.result
    if not result or type(result) ~= "table" then return nil end

    local songs = result.songs
    if not songs or type(songs) ~= "table" then return nil end

    -- 收集搜索结果
    local results = {}
    for _, song in ipairs(songs) do
        local entry = {
            id = tostring(song.id),
            title = song.name or "",
            artist = "",
            album = "",
            duration = 0,
        }
        -- 获取歌手名
        if song.artists and song.artists[1] then
            entry.artist = song.artists[1].name or ""
        end
        if song.album then
            entry.album = song.album.name or ""
        end
        if song.duration then
            entry.duration = math.floor(song.duration / 1000)
        end
        results[#results + 1] = entry
    end

    return results
end

function NetEase.get_lyrics(song_id)
    -- POST https://music.163.com/api/song/lyric?tv=-1&kv=-1&lv=-1&os=pc&id={song_id}
    local url = "https://music.163.com/api/song/lyric?tv=-1&kv=-1&lv=-1&os=pc&id=" .. song_id

    local headers = {
        ["Referer"] = "https://music.163.com",
        ["Cookie"] = "appver=2.0.2",
        ["X-Real-IP"] = "202.96.0.0",
        ["Content-Type"] = "application/x-www-form-urlencoded",
    }

    -- 异步HTTP（协程yield，不阻塞渲染线程）
    local body, err = fcc.http_post_async(url, "", headers)
    if not body then return nil end

    local data = fcc.json_decode(body)
    if not data or type(data) ~= "table" then return nil end

    if data.lrc and data.lrc.lyric then
        return data.lrc.lyric
    end

    return nil
end

-- ---------------------------------------------------------------------------
-- QQ音乐歌词下载
-- API 参考: foo_openlyrics/src/sources/qqmusic.cpp
-- ---------------------------------------------------------------------------

local QQMusic = {}

function QQMusic.search(artist, title)
    -- GET https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg?inCharset=utf-8&outCharset=utf-8&key={artist}+{title}
    local query = fcc.url_encode(artist .. " " .. title)
    local url = "https://c.y.qq.com/splcloud/fcgi-bin/smartbox_new.fcg"
                .. "?inCharset=utf-8&outCharset=utf-8&key=" .. query

    local headers = {
        ["Referer"] = "http://y.qq.com/portal/player.html",
    }

    -- 异步HTTP（协程yield，不阻塞渲染线程）
    local body, err = fcc.http_get_async(url, headers)
    if not body then return nil end

    local data = fcc.json_decode(body)
    if not data or type(data) ~= "table" then return nil end

    local song_obj = data.data
    if not song_obj or type(song_obj) ~= "table" then return nil end
    song_obj = song_obj.song
    if not song_obj or type(song_obj) ~= "table" then return nil end

    local itemlist = song_obj.itemlist
    if not itemlist or type(itemlist) ~= "table" then return nil end

    local results = {}
    for _, item in ipairs(itemlist) do
        local entry = {
            id = item.mid or "",
            title = item.name or "",
            artist = item.singer or "",
            album = "",
            duration = 0,
        }
        results[#results + 1] = entry
    end

    return results
end

function QQMusic.get_lyrics(song_mid)
    -- GET http://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?g_tk=5381&format=json&inCharset=utf-8&outCharset=utf-8&songmid={song_mid}
    local url = "http://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg"
                .. "?g_tk=5381&format=json&inCharset=utf-8&outCharset=utf-8&songmid=" .. song_mid

    local headers = {
        ["Referer"] = "http://y.qq.com/portal/player.html",
    }

    -- 异步HTTP（协程yield，不阻塞渲染线程）
    local body, err = fcc.http_get_async(url, headers)
    if not body then return nil end

    local data = fcc.json_decode(body)
    if not data or type(data) ~= "table" then return nil end

    if data.lyric then
        -- QQ音乐歌词是 base64 编码的
        local decoded = fcc.base64_decode(data.lyric)
        if decoded and #decoded > 0 then
            return decoded
        end
    end

    return nil
end

-- ---------------------------------------------------------------------------
-- 匹配评分: 比较搜索结果与期望的歌手/标题
-- 返回分数 (越高越好)
-- ---------------------------------------------------------------------------

local function similarity(expected, actual)
    if not expected or not actual then return 0 end
    expected = expected:lower()
    actual = actual:lower()
    if expected == actual then return 100 end
    -- 包含关系
    if actual:find(expected, 1, true) then return 80 end
    if expected:find(actual, 1, true) then return 70 end
    -- 简单词匹配
    local score = 0
    for word in expected:gmatch("%S+") do
        if actual:find(word:lower(), 1, true) then score = score + 20 end
    end
    return math.min(score, 60)
end

local function best_match(results, expected_artist, expected_title)
    if not results or #results == 0 then return nil end

    local best = nil
    local best_score = -1

    for i, entry in ipairs(results) do
        local title_score = similarity(expected_title, entry.title)
        local artist_score = 0
        if expected_artist and #expected_artist > 0 then
            artist_score = similarity(expected_artist, entry.artist)
        end
        -- 歌手权重与标题相同（而非0.5倍），歌手不匹配时大幅降低总分
        local score = title_score + artist_score
        -- 如果有期望歌手但搜索结果歌手完全不匹配，施加重罚
        if expected_artist and #expected_artist > 0 and artist_score < 50 then
            score = score - 40
        end
        -- 偏好靠前的结果（API通常已经按相关性排序）
        score = score - (i - 1) * 2

        if score > best_score then
            best_score = score
            best = entry
        end
    end

    return best, best_score
end

-- ---------------------------------------------------------------------------
-- 核心搜索与下载逻辑
-- ---------------------------------------------------------------------------

-- 全局候选列表 (供 C++ 侧读取)
fcc._lyric_candidates = nil

-- 搜索歌词：用所有候选策略搜索，收集去重后的候选列表
-- 返回 JSON 字符串，供 C++ UI 弹出选择
function fcc.search_lyrics(music_path)
    if not music_path or music_path == "" then
        return fcc.json_encode({error = "no path"})
    end

    local candidates_info = parse_artist_title(music_path)
    if #candidates_info == 0 then
        return fcc.json_encode({error = "no title"})
    end

    fcc.log("开始搜索歌词，共 " .. #candidates_info .. " 个搜索策略")

    -- 收集所有搜索结果 (去重)
    local all_results = {}  -- {source="netease"/"qqmusic", id=, title=, artist=, score=}
    local seen = {}  -- 去重 key = source .. "_" .. id

    for _, cand in ipairs(candidates_info) do
        local search_artist = cand.artist or ""
        local search_title = cand.title
        fcc.log("搜索策略 [" .. cand.source .. "]: " .. search_artist .. " - " .. search_title)

        -- 网易云搜索
        local ne_results = NetEase.search(search_artist, search_title)
        if ne_results then
            for _, entry in ipairs(ne_results) do
                local key = "netease_" .. entry.id
                if not seen[key] then
                    seen[key] = true
                    local score = 0
                    local ts = similarity(search_title, entry.title)
                    local as = 0
                    if search_artist and #search_artist > 0 then
                        as = similarity(search_artist, entry.artist)
                    end
                    score = ts + as
                    if search_artist and #search_artist > 0 and as < 50 then
                        score = score - 40
                    end
                    all_results[#all_results + 1] = {
                        source = "netease",
                        id = entry.id,
                        title = entry.title,
                        artist = entry.artist,
                        score = score,
                    }
                end
            end
        end

        -- QQ音乐搜索
        local qq_results = QQMusic.search(search_artist, search_title)
        if qq_results then
            for _, entry in ipairs(qq_results) do
                local key = "qqmusic_" .. entry.id
                if not seen[key] then
                    seen[key] = true
                    local score = 0
                    local ts = similarity(search_title, entry.title)
                    local as = 0
                    if search_artist and #search_artist > 0 then
                        as = similarity(search_artist, entry.artist)
                    end
                    score = ts + as
                    if search_artist and #search_artist > 0 and as < 50 then
                        score = score - 40
                    end
                    all_results[#all_results + 1] = {
                        source = "qqmusic",
                        id = entry.id,
                        title = entry.title,
                        artist = entry.artist,
                        score = score,
                    }
                end
            end
        end
    end

    -- 按分数排序
    table.sort(all_results, function(a, b) return a.score > b.score end)

    -- 限制候选数量
    local max_candidates = 10
    if #all_results > max_candidates then
        -- 只保留分数 >= 30 的
        local filtered = {}
        for i, r in ipairs(all_results) do
            if i <= max_candidates and r.score >= 30 then
                filtered[#filtered + 1] = r
            end
        end
        all_results = filtered
    end

    -- 存储到全局供下载使用
    fcc._lyric_candidates = all_results

    fcc.log("搜索完成，共 " .. #all_results .. " 个候选结果")

    -- 返回 JSON
    return fcc.json_encode({
        candidates = all_results,
        music_path = music_path,
    })
end

-- 根据候选索引下载歌词
-- candidates_json: search_lyrics 返回的 JSON
-- index: 选择的候选索引 (1-based)
function fcc.download_lyrics_by_id(music_path, source, song_id)
    if not music_path or not source or not song_id then
        return false, "invalid params"
    end

    local lrc_path = get_lrc_path(music_path)

    local lyrics = nil
    if source == "netease" then
        lyrics = NetEase.get_lyrics(song_id)
    elseif source == "qqmusic" then
        lyrics = QQMusic.get_lyrics(song_id)
    end

    if lyrics and #lyrics > 0 then
        fcc.write_file(lrc_path, lyrics)
        fcc.log("歌词已保存(" .. source .. "): " .. lrc_path)
        fcc.show_toast(tr("歌词已下载") .. "(" .. source .. ")")
        -- 请求主线程重建歌词源并显示（MusicLyrics 非线程安全，须经队列延迟）
        if fcc.rebuild_lyrics then fcc.rebuild_lyrics(music_path) end
        return true, source
    end

    fcc.log("获取歌词失败: " .. source .. " id=" .. song_id)
    return false, "no lyrics"
end

-- 下载歌词并保存到 .lrc 文件（自动选择最佳匹配，用于非交互式下载）
-- 返回 true/false 和描述字符串
function fcc.download_lyrics(music_path)
    if not music_path or music_path == "" then
        return false, "no path"
    end

    -- 检查是否已有 .lrc 文件
    local lrc_path = get_lrc_path(music_path)
    if fcc.file_exists(lrc_path) then
        return false, "lrc exists"
    end

    -- 搜索候选
    local json_str = fcc.search_lyrics(music_path)
    -- 直接使用全局候选列表（避免JSON往返的开销和潜在问题）
    local candidates = fcc._lyric_candidates
    if not candidates or #candidates == 0 then
        fcc.show_toast(tr("未找到歌词"))
        return false, "not found"
    end

    -- 自动选择策略：
    -- - 如果只有一个候选或最佳候选分数远超第二名 → 直接下载
    -- - 否则设置标志，等 on_update 弹窗让用户选择
    if #candidates == 1 then
        local best = candidates[1]
        fcc.log("唯一候选: " .. (best.artist or "?") .. " - " .. (best.title or "?") ..
                " (" .. best.source .. ", score=" .. tostring(best.score) .. ")")
        return fcc.download_lyrics_by_id(music_path, best.source, best.id)
    end

    -- 检查是否有明显优势的最佳匹配
    local best = candidates[1]
    local second = candidates[2]
    local bestScore = best.score or 0
    local secondScore = second.score or 0
    if bestScore >= 150 and bestScore - secondScore >= 50 then
        fcc.log("高置信匹配: " .. (best.artist or "?") .. " - " .. (best.title or "?") ..
                " (" .. best.source .. ", score=" .. tostring(bestScore) .. ")")
        return fcc.download_lyrics_by_id(music_path, best.source, best.id)
    end

    -- 多个候选 → 自动下载最佳匹配（候选选择UI无法在工作线程安全调用ImGui）
    fcc.log("共 " .. #candidates .. " 个候选，自动选择最佳匹配")
    local best2 = candidates[1]
    return fcc.download_lyrics_by_id(music_path, best2.source, best2.id)
end

-- Register i18n translations
regI18n()

-- ---------------------------------------------------------------------------
-- "下载歌词"菜单项注册
-- 原 C++ music_control_panel.cpp 面板歌词弹窗菜单项迁移至此。
-- afterLabel="##mlyrpop"：声明归属音乐面板歌词弹窗（C++ 侧按 afterLabel
-- 匹配渲染在弹窗顶部，同"设为封面"→"视频截帧"的定位机制）。
-- 菜单 label 由 C++ 侧 _(label) 翻译（i18n.cpp 已含"下载歌词"词条）。
-- 可见性回调：当前文件是音乐文件时才显示。
-- 点击回调在 Lua worker 线程执行（menuCallbackBridge→事件队列），
-- 与原 C++ fcc_lua_exec 异步执行等价，不阻塞 UI 线程。
-- ---------------------------------------------------------------------------
fcc.register_menu_item("下载歌词", function()
    local src = fcc.viewer_get_current_source and fcc.viewer_get_current_source() or ""
    if src == "" then return end
    -- 异步下载 — fcc.async 创建协程，HTTP期间yield（Lua state空闲，
    -- 渲染线程不受阻塞），完成后worker线程resume继续处理
    if fcc.async then
        fcc.async(function() fcc.download_lyrics(src) end)
    else
        fcc.download_lyrics(src)  -- 无async时的宿主回退（同步）
    end
end, "##mlyrpop", function()
    local src = fcc.viewer_get_current_source and fcc.viewer_get_current_source() or ""
    return is_music_path(src)
end)

fcc.log("lrc_download.lua 歌词下载脚本已加载（含下载歌词菜单）")
