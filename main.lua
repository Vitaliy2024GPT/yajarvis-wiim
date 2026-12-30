-- WiiM для Джарвиса. Колонка только отдаёт команды по домашней сети, звук играет WiiM.
-- Песни ищут плагины-источники (wiim-tidal и другие), этот плагин их запускает.

local SERVICES = {
  transport = { path = "rendertransport1", ns = "urn:schemas-upnp-org:service:AVTransport:1", instance = true },
  volume = { path = "rendercontrol1", ns = "urn:schemas-upnp-org:service:RenderingControl:1", instance = true },
  queue = { path = "PlayQueue1", ns = "urn:schemas-wiimu-com:service:PlayQueue:1" },
}
local QUEUE = "jarvis"
local OFFLINE = "WiiM не отвечает. Проверьте, что он включён и адрес в настройках плагина верный."

local SOURCES = {
  tidal = { name = "TIDAL", words = { "тайдале", "тайдала", "тайдал", "тидале", "тидала", "тидал", "tidal" } },
  youtube = { name = "YouTube Music", words = { "ютуб мьюзик", "ютуб музыка", "youtube music", "ютубе", "ютуба", "ютуб", "youtube" } },
  yandex = { name = "Яндекс Музыка", words = { "яндекс музыке", "яндекс музыки", "яндекс музыка", "яндексе", "яндекса", "яндекс" } },
  disk = { name = "диск", words = { "диске", "диска", "диск" } },
}
local SOURCE_ORDER = { "tidal", "youtube", "yandex", "disk" }

local S = { active = false, playing = false, paused = false, cur = {}, pos = 0, dur = 0, at = 0 }
local rows = {}
-- Ролик YouTube на планшете: { state, volume, title }. О нём сообщает «Экран Джарвиса». Пока ролик открыт, «пауза» и «громче» — ему.
local video
local function to_video(what, value)
  local ask = { what = "video", video = what, value = value }
  local r = jarvis.plugins.call("jarvis-screen", "screen_show", ask, { timeout_ms = 3500 })
  -- Экран как раз ждёт ответа от нас («что играет?»), и встречную просьбу Джарвис отклоняет. Шлём её вдогонку.
  if r.code == "denied" or r.code == "busy" then
    jarvis.plugins.call_async("jarvis-screen", "screen_show", ask, { timeout_ms = 3500 }, function() end)
    local after = { pause = "paused", resume = "playing", close = "closed" }
    r = { ok = true, result = { state = after[what] or video and video.state, volume = what == "volume" and value or nil } }
  end
  local v = r.ok and type(r.result) == "table" and r.result or {}
  if v.state == "closed" then video = nil end
  if video and v.state then video.state, video.volume = v.state, v.volume or video.volume end
  return v.state ~= nil
end

local own -- то, что WiiM играет по прямому адресу: { list, at, armed, left, timer }, см. «Диск и радио»
local skipped -- последнее переключение песни, см. skip

---------------------------------------------------------------- WiiM

local function origin()
  local a = tostring(jarvis.settings.address or ""):gsub("%s", "")
  local ip, port = a:match("^(%d+%.%d+%.%d+%.%d+):?(%d*)$")
  if not ip then return nil end
  return "http://" .. ip .. ":" .. (port ~= "" and port or "49152")
end

local function esc(s)
  return (tostring(s or ""):gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end

local ENTITIES = { amp = "&", quot = '"', apos = "'", lt = "<", gt = ">" }
local function unesc(s)
  s = s:gsub("&#x(%x+);", function(n) return utf8.char(tonumber(n, 16)) end)
  return (s:gsub("&#(%d+);", function(n) return utf8.char(tonumber(n)) end):gsub("&(%a+);", ENTITIES))
end

local function field(xml, name)
  if type(xml) ~= "string" then return nil end
  return xml:match("<" .. name .. "%s*>(.-)</" .. name .. ">") or xml:match("<" .. name .. "%s[^>]->(.-)</" .. name .. ">")
end

-- Возвращает тело ответа или nil. Команда считается принятой только при ответе «<Действие>Response».
local function call(service, action, args)
  local base = origin()
  if not base then return nil end
  local s = SERVICES[service]
  local body = '<?xml version="1.0"?><s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" '
    .. 's:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/"><s:Body><u:' .. action .. ' xmlns:u="' .. s.ns .. '">'
    .. (s.instance and "<InstanceID>0</InstanceID>" or "") .. (args or "")
    .. "</u:" .. action .. "></s:Body></s:Envelope>"
  -- WiiM обещает держать соединение открытым, но сразу его закрывает: просим новое на каждую команду.
  local function send()
    return pcall(jarvis.fetch, base .. "/upnp/control/" .. s.path, {
      method = "POST",
      timeout_ms = 3000,
      body = body,
      headers = {
        ["Content-Type"] = 'text/xml; charset="utf-8"', Connection = "close",
        SOAPACTION = '"' .. s.ns .. "#" .. action .. '"',
      },
    })
  end
  local at = jarvis.now()
  local ok, res = send()
  -- Связь сорвалась сразу: пробуем ещё раз. Переключение песни вслепую не повторяем, за ним следит skip.
  if not ok and action ~= "Next" and action ~= "Previous" and jarvis.now() - at < 1000 then ok, res = send() end
  if not ok or not res.ok or type(res.body) ~= "string" then return nil end
  if not res.body:find(action .. "Response", 1, true) then return nil end
  return res.body
end

local function seconds(s)
  local h, m, sec = tostring(s or ""):match("^(%d+):(%d+):(%d+)")
  return h and (tonumber(h) * 3600 + tonumber(m) * 60 + tonumber(sec)) or 0
end

local function tag(xml, name)
  local v = field(xml, "dc:" .. name) or field(xml, "upnp:" .. name) or field(xml, name)
  v = v and unesc(v):gsub("%c+", " ") or ""
  return v:match("^%s*(.-)%s*$")
end

-- После «следующей» WiiM может на миг ответить не то: «остановлен», без названия. Музыку считаем
-- законченной или чужой, только если так держится.
local GAP = 6000

-- Качество звука: 1 — сжатый, 2 — без сжатия, 3 — точнее, чем на компакт-диске.
local SOUND = { "сжатый звук", "без сжатия", "высшее качество" }
local capped -- лучшее, что WiiM на деле получает из TIDAL: подписка или настройка WiiM могут не давать больше
local function cap() capped = capped or tonumber(jarvis.store.get("tidal_level")) or 3 return capped end

-- Что WiiM сам говорит о звуке этой песни. Числа бывают не сразу: сначала он открывает файл.
local function heard(meta)
  local n = function(name) return tonumber(field(meta, "song:" .. name) or "") or 0 end
  local r = { rate = n("rate_hz"), bits = n("format_s"), kbps = n("bitrate"), word = (field(meta, "song:actualQuality") or ""):upper() }
  if r.kbps > 20000 then r.kbps = r.kbps // 1000 end
  return (r.rate > 0 or r.word ~= "") and r or nil
end
local probe = {} -- о какой песне уже спросили отдельно
local function judge(t, meta, playing)
  local h = heard(meta)
  if not h and playing and t.pos >= 4 and probe.id ~= t.id then
    probe = { id = t.id }
    probe.h = heard(unesc(field(call("transport", "GetInfoEx"), "TrackMetaData") or ""))
  end
  h = h or probe.id == t.id and probe.h or nil
  t.heard = h
  local known, fine = t.known, h and (h.rate > 48000 or h.bits > 16)
  -- Файл с диска и из Яндекса мы выбрали сами и знаем, сжат ли он. WiiM добавляет только точность.
  if own then return known and (known > 1 and fine and 3 or known) end
  if not h or not t.id:match("^%d+$") then return nil end
  local level
  if h.word:find("HI_?RES_LOSSLESS") then level = 3
  elseif h.word:find("LOSSLESS") then level = fine and 3 or 2
  elseif h.word == "HIGH" or h.word == "LOW" then level = 1
  elseif fine then level = 3
  elseif h.kbps > 0 then level = h.kbps > 330 and 2 or 1 end
  if level and known and t.pos >= 8 and (level < known and level ~= cap() or level > cap()) then
    capped = level
    jarvis.store.set("tidal_level", level)
  end
  return level
end

-- Свежее состояние с самого WiiM. nil — WiiM не ответил.
local function read()
  local info = field(call("transport", "GetTransportInfo"), "CurrentTransportState")
  if not info then return nil end
  local position = call("transport", "GetPositionInfo")
  if not position then return nil end
  local meta = unesc(field(position, "TrackMetaData") or "")
  local t = {
    state = info,
    id = field(meta, "song:id") or "",
    title = tag(meta, "title"),
    artist = tag(meta, "artist"),
    album = tag(meta, "album"),
    cover = tag(meta, "albumArtURI"),
    pos = seconds(field(position, "RelTime")),
    dur = seconds(field(position, "TrackDuration")),
  }
  local uri = unesc(field(position, "TrackURI") or "")
  t.sung, t.raw = t.artist, table.concat({ t.id, t.title, t.artist, uri }, "\n")
  if own then
    for i, r in ipairs(own.list) do if uri ~= "" and (r.url == uri or r.spare == uri) then t.here = i end end
    -- Адрес WiiM мог заменить конечным: тогда узнаём по названию.
    if not t.here and own.list[own.at].live then
      local r = own.list[own.at]
      if r.title == t.title or r.title == t.album then t.here = own.at end
    elseif not t.here and t.title ~= "" then
      for i = #own.list, own.at, -1 do if own.list[i].title == t.title then t.here = i end end
    end
    local r = own.list[t.here]
    if r then
      if t.dur == 0 and not r.live then t.dur = tonumber(r.duration) or 0 end
      -- Станция иногда присылает, что сейчас в эфире.
      if r.live then t.air = t.title ~= "" and t.title ~= r.title and (t.artist ~= "" and t.artist .. " — " or "") .. t.title or nil end
      t.ours, t.id, t.title, t.artist, t.album, t.cover = true, r.id, r.title, t.air or r.artist, r.album or "", r.cover or ""
      t.known = r.level
    end
  end
  local playing = info == "PLAYING" or info == "TRANSITIONING"
  local paused = info == "PAUSED_PLAYBACK" or info == "PAUSED"
  S.at, S.last = jarvis.now(), t
  for _, r in ipairs(rows) do if r.id == t.id or (t.id == "" and r.title == t.title) then t.ours, t.known = true, r.level end end
  local fine = t.ours and (playing or paused)
  if S.active and not fine then
    S.gap = S.gap or S.at
    if S.at - S.gap < GAP then return t end
  end
  S.gap = nil
  S.playing, S.paused, S.pos, S.dur = playing, paused, t.pos, t.dur
  -- Музыку сменили в приложении WiiM: она уже не наша, «стоп» Джарвиса её не касается.
  S.active = S.active and fine == true
  if S.playing or S.paused then
    t.level = judge(t, meta, playing)
    S.cur = {
      ID = t.id ~= "" and t.id or t.title, Title = t.title, Author = t.artist, Duration = t.dur,
      album = t.album, cover = t.cover:match("^https?://") and t.cover or nil,
      level = t.level, heard = t.heard,
    }
  else
    S.active = false
  end
  return t
end

local function remote()
  -- Ролик для Джарвиса — такая же музыка: тогда он сам, без GPT, слышит «стоп», «пауза» и «продолжи».
  if video then
    return { active = true, playing = video.state == "playing", paused = video.state == "paused", cur = { Title = video.title, Author = "YouTube" },
      pos = 0, dur = 0, status = "На планшете ролик «" .. video.title .. "»" }
  end
  return {
    active = S.active, playing = S.active and S.playing, paused = S.active and S.paused,
    cur = S.active and S.cur or {}, pos = S.pos, dur = S.dur,
    status = S.active and (S.paused and "WiiM на паузе" or ("На WiiM играет «" .. (S.cur.Title or "") .. "»")) or "",
  }
end

local function done(value) return { value = value == nil and true or value, state = remote() } end
local function failed(text) return { error = text, state = remote() } end

---------------------------------------------------------------- Запуск

local function queue_xml(list)
  local out = {}
  for i, t in ipairs(list) do
    local didl = '<?xml version="1.0" encoding="UTF-8"?><DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" '
      .. 'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/">'
      .. '<upnp:class>object.item.audioItem.musicTrack</upnp:class><item id=""><dc:title>' .. esc(t.title)
      .. "</dc:title><upnp:artist>" .. esc(t.artist) .. "</upnp:artist><upnp:album>" .. esc(t.album)
      .. "</upnp:album><upnp:albumArtURI>" .. esc(t.cover) .. "</upnp:albumArtURI></item></DIDL-Lite>"
    out[i] = "<Track" .. i .. "><Id>" .. esc(t.id) .. "</Id><URL></URL><Metadata>" .. esc(didl)
      .. "</Metadata><Source>Tidal</Source></Track" .. i .. ">"
  end
  return '<?xml version="1.0"?><PlayList><ListName>' .. QUEUE .. "</ListName><ListInfo><QueueVersion>2.0</QueueVersion>"
    .. "<SourceName>Tidal</SourceName><PicUrl></PicUrl><ContentType>songlist</ContentType><TotalNumber>" .. #list
    .. "</TotalNumber><TrackNumber>" .. #list .. "</TrackNumber><LastPlayIndex>1</LastPlayIndex></ListInfo><Tracks>"
    .. table.concat(out) .. "</Tracks></PlayList>"
end

-- Сколько занял последний запуск, по шагам. Видно по кнопке «Проверить».
local spent = {}
local function lap(name, from) spent[#spent + 1] = name .. " " .. string.format("%.1f", (jarvis.now() - from) / 1000) return jarvis.now() end

---------------------------------------------------------------- Диск и радио

-- Песни с диска и радио играют по прямому адресу, без очереди WiiM: следующую песню подаём мы сами.
local function let_go()
  if own and own.timer then jarvis.timers.cancel(own.timer) end
  own = nil
end

-- Список песен переживает перезапуск плагина. Недолгие ссылки Яндекса не храним: их просим заново.
local KEEP = { "id", "title", "artist", "album", "cover", "duration", "level", "gain", "live", "by", "mime" }
local function remember()
  local out = {}
  for i, t in ipairs(rows) do
    out[i] = {}
    for _, k in ipairs(KEEP) do out[i][k] = t[k] end
    if not t.by then out[i].url, out[i].spare = t.url, t.spare end
  end
  -- На колонке бывает мало места: не записалось — музыка всё равно играет.
  pcall(jarvis.store.set, "list", { rows = out, at = own and own.at, plain = own and own.plain })
end

local function put(t, next, url, mime)
  local didl = '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" '
    .. 'xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/"><item id="' .. esc(t.id) .. '" parentID="0" restricted="1"><dc:title>' .. esc(t.title)
    .. "</dc:title><upnp:artist>" .. esc(t.artist) .. "</upnp:artist><dc:creator>" .. esc(t.artist) .. "</dc:creator><upnp:album>" .. esc(t.album)
    .. "</upnp:album>" .. ((t.cover or "") ~= "" and "<upnp:albumArtURI>" .. esc(t.cover) .. "</upnp:albumArtURI>" or "")
    .. '<upnp:class>object.item.audioItem.musicTrack</upnp:class><res protocolInfo="http-get:*:' .. esc(mime) .. ':*">' .. esc(url)
    .. "</res></item></DIDL-Lite>"
  local name = next and "NextURI" or "CurrentURI"
  return call("transport", next and "SetNextAVTransportURI" or "SetAVTransportURI",
    "<" .. name .. ">" .. esc(url) .. "</" .. name .. "><" .. name .. "MetaData>" .. esc(didl) .. "</" .. name .. "MetaData>")
end

-- WiiM принял команду, но играет прежнее: у другого исполнителя бывает песня с таким же названием.
local function alike(a, b)
  a, b = jarvis.norm(a), jarvis.norm((b:gsub(",.*$", "")))
  return a == "" or b == "" or a:find(b, 1, true) ~= nil or b:find(a, 1, true) ~= nil
end
local function still(t, before, want) return before ~= nil and t.raw == before and not alike(t.sung, want.artist) end

local start_own
local lift_to -- громкость для тихих записей, ниже

-- Песне с диска адрес известен сразу. Ссылка Яндекс Музыки живёт недолго: просим её у плагина-источника перед самым запуском.
local FRESH = 60000
local function ready(t)
  if not t.by or (t.url and jarvis.now() - t.got < FRESH) then return true end
  local r = jarvis.plugins.call("wiim-" .. t.by, "wiim_" .. t.by .. "_link", { id = t.id }, { timeout_ms = 9000 })
  local d = r.ok and type(r.result) == "table" and r.result or {}
  if not d.url then return false, d.error or "Не получил ссылку на песню «" .. t.title .. "»." end
  t.url, t.spare, t.mime, t.level, t.got = d.url, d.spare, d.mime, d.level, jarvis.now()
  return true
end

-- Раз в три секунды: WiiM перешёл к следующей песне — готовим ещё одну; не перешёл сам — включаем её.
local function follow()
  local t = S.last
  if jarvis.now() - S.at > 2500 then t = read() end
  if not own or not t then return end
  if not S.active then lift_to(0) return let_go() end
  if own.list[1].live then return end
  if t.here and t.here ~= own.at then own.at, own.left = t.here, nil end
  if t.here and t.state == "PLAYING" and not own.plain then lift_to(own.list[own.at].gain) end
  local after = own.list[own.at + 1]
  if t.here and t.state == "PLAYING" then
    -- На стыке песен WiiM на миг называет нулевую позицию: ей не верим.
    if t.pos > 0 then own.left = t.dur - t.pos end
    -- Недолгую ссылку готовим к концу песни, постоянную — сразу.
    if after and own.armed ~= own.at and (not after.by or (own.left or 99) < 40) and ready(after)
      and put(after, true, after.url, after.mime) then own.armed = own.at end
  elseif t.state == "STOPPED" and own.left and own.left < 9 then
    -- Песня доиграла. Остановили посреди песни — значит, так захотел человек.
    spent = {}
    local list, i, plain = own.list, own.at, own.plain
    own.left = nil
    if after and not start_own(list, i + 1, plain).error then return end
    -- Одна песня не далась — пробуем ещё одну, дальше не мучаем.
    if after and list[i + 2] and after.by and not start_own(list, i + 2, plain).error then return end
    lift_to(0)
    let_go()
  end
end

-- Плагин перезапустился посреди песни: Джарвис считает, что музыки нет, и «стоп» с «паузой» до неё не доходят.
-- Сам спросить он не догадается, поэтому «Громче и тише» напоминает ему (unseen), а здесь отвечаем на напоминание.
local unseen, told_at = false, -1e9
local function told() return jarvis.now() - told_at < 6000 end

-- После перезапуска: играет песня из прежнего списка — продолжаем с ним, иначе это чужая музыка и списка нет.
local function recall(tries)
  if own or #rows > 0 or not origin() then return end
  local saved = jarvis.store.get("list")
  if not saved then return end
  rows, S.active = saved.rows, true
  if saved.at then own = { list = rows, at = saved.at, plain = saved.plain } end
  local t = read()
  if t and t.ours and (S.playing or S.paused) and (not own or t.here) then
    if own then own.at, own.timer = t.here, jarvis.timers.every(3000, follow) end
    unseen = true
    return
  end
  rows, own, S.active, S.gap, S.at = {}, nil, false, nil, 0
  -- WiiM мог промолчать или как раз менял песню.
  if tries > 1 then jarvis.timers.after(3000, function() recall(tries - 1) end) end
end

-- Откуда песня: человеку не видно, нашлась она в TIDAL или в Яндексе.
local function whence(t) return t.live and "" or t.by == "yandex" and ", из Яндекс Музыки" or ", с домашнего диска" end

start_own = function(list, i, plain)
  local at = jarvis.now()
  local t, taken, before = list[i], nil, S.last and S.last.raw
  local fine, why = ready(t)
  if not fine then return failed(why) end
  if t.by then at = lap("ссылка", at) end
  let_go()
  call("transport", "Stop")
  if not plain then lift_to(t.gain) end
  for _, url in ipairs({ t.url, t.spare }) do
    -- Поток AAC усилитель берёт, только если не называть его вид.
    taken = put(t, false, url, t.mime) or put(t, false, url, "*")
    if taken then taken = call("transport", "Play", "<Speed>1</Speed>") end
    if taken then break end
  end
  if not taken then return failed("WiiM не принял " .. (t.live and "станцию «" or "песню «") .. t.title .. "».") end
  at = lap("команда", at)
  rows, skipped, S.gap = list, nil, nil
  own = { list = list, at = i, plain = plain }
  remember()
  local deadline = jarvis.now() + 9000
  repeat
    local now = read()
    if not own then break end
    if now and now.state == "PLAYING" and now.here == i and (t.live or not still(now, before, t)) then
      lap("звук", at)
      S.active, S.playing, S.paused = true, true, false
      S.cur.ID, S.cur.Title, S.cur.Author = t.id, t.title, t.artist
      own.timer = jarvis.timers.every(3000, follow)
      return done({ ID = t.id, Title = t.live and t.title or t.artist .. " — " .. t.title .. whence(t), Author = t.artist, Duration = t.duration })
    end
  until jarvis.now() > deadline
  let_go()
  return failed(t.live and "Станция «" .. t.title .. "» не заиграла." or "WiiM получил песню «" .. t.title .. "», но она пока не заиграла.")
end

-- Песня уже играет, а что будет после неё, спрашиваем следом: так музыка начинается раньше.
local function extend(list)
  local r = own and own.list == list and jarvis.plugins.call("wiim-" .. list[1].by, "wiim_" .. list[1].by .. "_find",
    { query = "", kind = "more", id = list.more }, { timeout_ms = 9000 }) or {}
  local used = { [jarvis.norm(list[1].title)] = true }
  for _, t in ipairs(r.ok and type(r.result) == "table" and r.result.tracks or {}) do
    local name = jarvis.norm(t.title)
    if not used[name] then used[name] = true list[#list + 1] = t end
  end
  if r.ok then remember() end
end

local function start(list)
  local at = jarvis.now()
  if video then to_video("close") video = nil end
  if list[1].url or list[1].by then
    if not read() then return failed(OFFLINE) end
    local r = start_own(list, 1)
    if list.more and not r.error then jarvis.timers.after(1500, function() extend(list) end) end
    return r
  end
  local before = read()
  if not before then return failed(OFFLINE) end
  at = lap("связь", at)
  if not call("queue", "CreateQueue", "<QueueContext>" .. esc(queue_xml(list)) .. "</QueueContext>") then
    return failed("WiiM не принял песню. Повторять сам не буду.")
  end
  at = lap("очередь", at)
  lift_to(0)
  if not call("queue", "PlayQueueWithIndex", "<QueueName>" .. QUEUE .. "</QueueName><Index>1</Index>") then
    return failed("WiiM получил песню, но не подтвердил запуск. Повторять сам не буду.")
  end
  at = lap("команда", at)
  let_go()
  rows, skipped = list, nil
  remember()
  local want = list[1]
  local deadline = jarvis.now() + 8000
  repeat
    local t = read()
    if t and t.state == "PLAYING" and (t.id == want.id or (t.title == want.title and not still(t, before.raw, want))) then
      lap("звук", at)
      S.active = true
      S.cur.ID, S.cur.Title, S.cur.Author = want.id, want.title, want.artist
      return done({ ID = want.id, Title = want.artist .. " — " .. want.title, Author = want.artist, Duration = want.duration })
    end
  until jarvis.now() > deadline
  return failed("WiiM получил песню «" .. want.title .. "», но она пока не заиграла.")
end

---------------------------------------------------------------- Что просили

local function trim(s) return (s:gsub("%s+", " "):match("^%s*(.-)%s*$")) end

-- «… на виим» — и так всегда туда, слово просто убираем.
local HERE = { "виим", "виме", "вииме", "wiim", "усилителе" }

-- Источник, названный в фразе: «включи Стинга в тайдале», «… на ютубе», «… с диска».
local function split_source(query)
  for _, word in ipairs(HERE) do
    local tail = " на " .. word
    local low = jarvis.norm(query)
    if low:sub(-#tail) == tail then query = low:sub(1, #low - #tail) end
  end
  local q = " " .. trim(query) .. " "
  local low = " " .. jarvis.norm(query) .. " "
  for _, id in ipairs(SOURCE_ORDER) do
    for _, word in ipairs(SOURCES[id].words) do
      for _, prep in ipairs({ " в ", " на ", " из ", " с ", " со " }) do
        local tail = prep .. word .. " "
        if low:sub(-#tail) == tail then
          local rest = trim(low:sub(1, #low - #tail))
          -- Сохраняем исходный регистр, если нормализация не изменила длину фразы.
          if #low == #q then rest = trim(q:sub(1, #q - #tail)) end
          return id, rest
        end
      end
    end
  end
  return nil, trim(query)
end

-- «Включи Земфиру в лучшем качестве»: сравнить TIDAL, Яндекс и диск и взять, где звук лучше.
local BEST = {}
for _, a in ipairs({ "в", "с" }) do
  for _, b in ipairs({ "самом лучшем", "самым лучшим", "наилучшем", "наилучшим", "лучшем", "лучшим", "максимальном", "максимальным", "высоком", "высоким", "высшем", "хорошем", "хорошим" }) do
    for _, c in ipairs({ "качестве звука", "качеством звука", "качестве", "качеством", "звуке", "звуком" }) do BEST[#BEST + 1] = " " .. a .. " " .. b .. " " .. c .. " " end
  end
end
for _, x in ipairs({ "где лучше качество", "где качество лучше", "где лучше звук", "где звук лучше", "без сжатия", "лучшее качество", "лучшего качества" }) do BEST[#BEST + 1] = " " .. x .. " " end
local function split_best(query)
  local low = " " .. jarvis.norm(query) .. " "
  for _, x in ipairs(BEST) do
    local from, to = low:find(x, 1, true)
    if from then return true, trim(low:sub(1, from) .. low:sub(to)) end
  end
  return false, query
end

local KINDS = {
  { "album", { "альбом" } },
  { "playlist", { "плейлист", "подборку", "подборка" } },
  { "artist", { "исполнителя", "группу", "певицу", "певца", "артиста" } },
  { "track", { "песню", "трек", "композицию" } },
}
local function split_kind(query)
  local first, rest = query:match("^(%S+)%s+(.+)$")
  if first then
    local word = jarvis.norm(first)
    for _, k in ipairs(KINDS) do
      for _, w in ipairs(k[2]) do
        if w == word then return k[1], rest end
      end
    end
  end
  return "any", query
end

local function find(source, kind, query, extra)
  local plugin = "wiim-" .. source
  local args = extra or {}
  args.query, args.kind = query, kind
  local reply = jarvis.plugins.call(plugin, "wiim_" .. source .. "_find", args, { timeout_ms = 15000 })
  if not reply.ok then
    if reply.code == "not_found" then
      return nil, "Плагин «" .. SOURCES[source].name .. "» не установлен или выключен."
    end
    return nil, SOURCES[source].name .. " не ответил."
  end
  local r = reply.result
  if type(r) == "string" then return nil, r end
  if type(r) ~= "table" then return nil, SOURCES[source].name .. " ответил непонятно." end
  if r.error then return nil, r.error, nil, r end
  if type(r.tracks) ~= "table" or #r.tracks == 0 then return nil, "Ничего не нашёл." end
  r.tracks.more = r.more
  return r.tracks, nil, r.doubt, r
end

-- Станцию узнаёт плагин «Радио»: только он знает их названия. Второе значение — ошибка: станцию просили, но её нет.
local function radio(text)
  local reply = jarvis.plugins.call("wiim-radio", "wiim_radio_find", { query = text }, { timeout_ms = 1500 })
  local r = reply.ok and type(reply.result) == "table" and reply.result or {}
  return type(r.tracks) == "table" and r.tracks or nil, r.error
end

-- Та же песня в другом месте: ищем по имени из первого. Приписки в скобках везде разные, «(Go Baby Go)» или «(Remastered)»,
-- их убираем; а концерт, ремикс и подобное — уже другая запись.
local OTHER = { "live", "remix", "mix", "acoustic", "demo", "cover", "karaoke", "instrumental", "ремикс", "концерт", "акустик", "минус", "караоке" }
local function bare(t)
  local title = t.title:gsub("%s*[%(%[]([^%)%]]*)[%)%]]", function(x)
    for _, w in ipairs(OTHER) do if jarvis.norm(x):find(w, 1, true) then return nil end end
    return ""
  end):gsub("%s+%-%s+[^%-]*[Rr]emaster.*$", "")
  return t.artist:gsub(",.*$", "") .. " " .. title
end
-- Что нашлось в каждом месте и насколько хорош там звук. Первое в списке — лучшее; поровну — порядок как всегда.
local function compare(kind, query)
  local from, out, base = jarvis.now(), {}, nil
  for i, id in ipairs({ "tidal", "yandex", "disk" }) do
    if jarvis.now() - from < 11000 then
      local ask, what, args = query, kind, { strict = i > 1 }
      if base and base.song then ask, what = bare(base.list[1]), "track" elseif base and base.artist then what = "artist" end
      local list, _, doubt, r = find(id, what, ask, args)
      if list and not doubt then
        local t = list[1]
        local fine = not t.by or ready(t)
        local level = t.level or 1
        if id == "tidal" then level = math.min(level, cap()) end
        if fine then
          out[#out + 1] = { id = id, list = list, level = level, order = i, song = r.song }
          base = base or { list = list, song = r.song or kind == "track", artist = r.artist }
        end
      end
    end
  end
  table.sort(out, function(a, b) if a.level ~= b.level then return a.level > b.level end return a.order < b.order end)
  return out
end
local function title_of(id) return id == "disk" and "домашний диск" or SOURCES[id].name end
local function verdict(found)
  local out = {}
  for _, x in ipairs(found) do out[#out + 1] = title_of(x.id) .. " — " .. SOUND[x.level] end
  return table.concat(out, ", ")
end

-- Место не названо, а в TIDAL нет или нашлось не то: смотрим в Яндекс Музыке, потом на домашнем диске.
local SPARE = { "yandex", "disk" }

-- Находит, что включить. Ошибка — готовый ответ.
local function choose(kind, query, extra)
  local best, words = split_best(query or "")
  local source, rest = split_source(words)
  if kind == "any" and not source then
    local list, err = radio(rest)
    if err or list then return list, err end
  end
  local chosen = source
  if source == "youtube" then return nil, "YouTube показывает на планшете инструмент youtube_show: вызови его с query «" .. rest .. "»." end
  source = source or jarvis.settings.source or "disk"
  if kind == "any" then kind, rest = split_kind(rest) end
  if rest == "" and kind ~= "liked" and source ~= "disk" then return nil, "Скажите, что включить." end
  local at = jarvis.now()
  if best and not chosen and kind ~= "liked" and kind ~= "playlist" then
    local found = compare(kind, rest)
    if found[1] then
      spent = {}
      lap("сравнение", at)
      found[1].list.note = #found > 1 and ". Сравнил звук: " .. verdict(found) or ". Больше нигде этого нет, сравнить не с чем"
      return found[1].list, nil, found[1]
    end
  end
  local list, err, doubt, more = find(source, kind, rest, extra)
  if not chosen and source ~= "disk" and (doubt or not list) and kind ~= "liked" and kind ~= "playlist" then
    for _, id in ipairs(SPARE) do
      if id ~= source then
        local other, _, _, r = find(id, kind, rest, { strict = id == "disk" or list ~= nil })
        if other then
          list, more = other, r
          -- Название было расслышано неточно, теперь известно верное: в TIDAL та же песня звучит лучше.
          if r and r.guess and source == "tidal" then
            local exact, _, unsure = find(source, "track", bare(other[1]), { sure = true })
            if exact and not unsure then list, more = exact, nil end
          end
          break
        end
        if id == "yandex" and err and r and r.miss then err = err:gsub("^В TIDAL нет", "Ни в TIDAL, ни в Яндекс Музыке нет", 1) end
      end
    end
  end
  spent = {}
  lap("поиск", at)
  return list, err, more
end

local function play(kind, query, extra)
  local list, err = choose(kind, query, extra)
  if not list then return failed(err) end
  local r = start(list)
  if list.note and not r.error and type(r.value) == "table" then
    r.value.Title = r.value.Title .. (list[1].url and "" or ", из TIDAL") .. list.note
  end
  return r
end

-- Сравнить, ничего не включая.
local function quality(query)
  local kind, rest = split_kind(select(2, split_source(select(2, split_best(query)))))
  if rest == "" then return "Скажите, какую песню сравнить." end
  local found = compare(kind, rest)
  if #found == 0 then return "Нигде не нашёл «" .. rest .. "»." end
  local t = found[1].list[1]
  local tie = found[2] and found[2].level == found[1].level
  return "«" .. t.artist .. " — " .. t.title .. "»: " .. verdict(found) .. ". "
    .. (#found == 1 and "В других местах этого нет." or tie and "Лучшее качество одинаковое." or "Лучше всего: " .. title_of(found[1].id) .. ".")
    .. " Сравнивается качество файла, а не удачность самой записи."
end

---------------------------------------------------------------- Управление

local function simple(service, action, args, want, wait)
  if not call(service, action, args) then return failed(OFFLINE) end
  local deadline = jarvis.now() + (wait or 3000)
  repeat
    local t = read()
    if t and want(t) then return done() end
  until jarvis.now() > deadline
  return failed("WiiM не подтвердил команду.")
end

-- Следующая и предыдущая. «Назад» в начале песни включает прошлую, позже — начинает эту сначала.
-- Одну просьбу выполняют двое: готовая фраза (phrase) и GPT. Вторую половину той же просьбы пропускаем.
-- Позвали заново — это уже другая просьба (см. on_event).
local AGAIN = 12000
-- В разговоре её же выполняют быстрая команда Джарвиса и GPT, по виду они одинаковы.
-- Слово без имени приходит вне разговора и считается каждый раз.
local ECHO = 4000
local function skip(action, from)
  local talk = jarvis.dialog.active()
  local twin = false
  if skipped and skipped.action == action then
    local ago = jarvis.now() - skipped.at
    if skipped.from ~= from then twin = ago < AGAIN
    elseif from == "gpt" then twin = skipped.talk and ago < ECHO end
  end
  skipped = nil
  if twin then
    read()
    return done()
  end
  -- Сразу после прошлого переключения WiiM бывает занят загрузкой и молчит: спрашиваем ещё раз.
  local before = read() or read()
  if not before then return failed(OFFLINE) end
  if own then
    local n, i = #own.list, own.at + (action == "Next" and 1 or -1)
    if own.list[1].live then i = (i - 1) % n + 1
    elseif action ~= "Next" and before.pos > 5 then i = own.at end
    if i > n then return failed("Это последняя песня.") end
    spent = {}
    local r = start_own(own.list, math.max(1, i), own.plain)
    if not r.error then skipped = { action = action, from = from, talk = talk, at = jarvis.now() } end
    return r
  end
  local function moved(t) return t.id ~= before.id or t.title ~= before.title or t.pos < before.pos end
  -- Песня сменилась, но ещё грузится — уже выполнено. Обычно хватает секунды, медленной сети даём семь.
  local function go()
    return simple("transport", action, nil, function(t)
      return moved(t) and (t.state == "PLAYING" or (t.state == "TRANSITIONING" and t.title ~= "" and t.title ~= before.title))
    end, 7000)
  end
  local at = jarvis.now()
  local r = go()
  if r.error == OFFLINE then
    -- Ответ пропал, но WiiM мог команду получить и выполнить чуть позже. Если он долго думал, второй раз не просим вовсе,
    -- иначе песня перескочит. Если связь оборвалась сразу, ждём три секунды и только тогда повторяем.
    local slow = jarvis.now() - at > 1500
    local deadline = jarvis.now() + (slow and 6000 or 3000)
    local t
    repeat t = read() until (t and moved(t)) or jarvis.now() > deadline
    if t and moved(t) then r = done()
    elseif t then r = slow and failed("WiiM не подтвердил команду.") or go() end
  end
  if not r.error then skipped = { action = action, from = from, talk = talk, at = jarvis.now() } end
  return r
end

-- Быстрый запуск (quick) уже выполнил просьбу, а GPT через несколько секунд присылает её же.
local quick_done
local gpt_played = -1e9 -- когда закончился запуск от GPT
local declined -- что расслышали, но сами не нашли: GPT подскажет, как это пишется

-- «Включи, пожалуйста» после совета послушать Майлза Дэвиса: GPT присылает одно слово «музыка».
-- Искать его нельзя, найдётся песня «Музыка». Что советовали, GPT может посмотреть сам.
local NAMELESS = { ["музыка"] = true, ["музыку"] = true, ["музыки"] = true, ["music"] = true, ["песня"] = true, ["песню"] = true, ["песни"] = true,
  ["трек"] = true, ["какую"] = true, ["какая"] = true, ["какой"] = true, ["нибудь"] = true, ["что"] = true, ["любую"] = true, ["любая"] = true,
  ["мне"] = true, ["включи"] = true, ["поставь"] = true, ["пожалуйста"] = true }
local function nameless(query)
  local any = false
  for w in jarvis.norm(tostring(query or "")):gmatch("%S+") do
    if not NAMELESS[w] then return false end
    any = true
  end
  return any
end

-- «Включи Queen… Mustapha»: после исполнителя помолчали, и он уже включился сам. GPT дослушал до конца: слов больше — ищем названное.
local AROUND = { ["the"] = true, ["группа"] = true, ["группу"] = true, ["группы"] = true, ["песня"] = true, ["песню"] = true, ["песни"] = true, ["музыка"] = true, ["музыку"] = true }
local function named(text)
  local n = 0
  for w in jarvis.norm(tostring(text or "")):gmatch("%S+") do if not AROUND[w] then n = n + 1 end end
  return n
end
-- Те же слова в любом порядке — та же просьба.
local function key(text)
  local out = {}
  for w in jarvis.norm(select(2, split_source(tostring(text or "")))):gmatch("%S+") do if not AROUND[w] then out[#out + 1] = w end end
  table.sort(out)
  return table.concat(out, " ")
end
local function finish(q, query)
  local same = { value = q.result.value, error = q.result.error, state = remote() }
  if q.result.error then return same end
  if split_best(tostring(query or "")) then return play("any", query) end
  local more = named(query) > named(q.asked)
  -- Слов не больше, но они другие: сами мы могли ослышаться («Квин» вместо «Стинг»). Сверяем то, что нашлось, а не буквы.
  if not more and (q.list[1].url or q.list[1].by or key(query) == key(q.asked)) then return same end
  local list, _, found = choose("any", query)
  if not list then
    if not more then return same end
    return failed("Играет " .. q.first.artist .. " — " .. q.first.title .. ", а «" .. tostring(query) .. "» не нашлось. Скажи об этом человеку.")
  end
  local function twin(a, b) return a.id == b.id or (a.title == b.title and a.artist == b.artist) end
  if twin(list[1], q.first) then return same end
  if not more and not (found and found.song) then
    -- Подборки и альбомы собираются каждый раз по-разному. Меняем музыку, только если назван другой исполнитель.
    if not (found and found.artist) then return same end
    for _, t in ipairs(list) do if twin(t, q.first) then return same end end
  end
  return start(list)
end

-- GPT порой передаёт одну и ту же просьбу дважды подряд: песня уже играет, заново её не начинаем.
local last_play
local OPS = {
  play = function(a)
    local q = quick_done
    quick_done = nil
    if q and jarvis.now() - q.at < 15000 then return finish(q, a.query) end
    local words = jarvis.norm(tostring(a.query or ""))
    local p = last_play
    if p and p.words == words and jarvis.now() - p.at < 8000 and S.active then
      local t = read()
      if t and (t.state == "PLAYING" or t.state == "TRANSITIONING") and t.ours and S.cur.ID == p.id then return done(p.value) end
    end
    if nameless(a.query) then
      return failed("Не названо, что включить. Посмотри recall_conversation: если только что называли или советовали исполнителя, "
        .. "альбом или жанр, сразу вызови play_music с ним. Если не называли, спроси, что поставить.")
    end
    local d = declined
    declined = nil
    local r = play("any", a.query, d and jarvis.now() - d.at < 20000 and { heard = d.name } or nil)
    gpt_played = jarvis.now()
    last_play = not r.error and { words = words, at = gpt_played, value = r.value, id = S.cur.ID } or nil
    return r
  end,
  play_liked = function(a) return play("liked", a.query, { shuffle = a.shuffle == true }) end,
  play_playlist = function(a) return play("playlist", a.query or a.title or a.id, { shuffle = a.shuffle == true }) end,
  pause = function()
    -- Нам только напомнили, что музыка на паузе: команда не нужна.
    if told() then read() return done() end
    -- Радио усилитель вместо паузы может остановить.
    local live = own and own.list[1].live
    return simple("transport", "Pause", nil, function(t) return t.state:find("^PAUSED") ~= nil or (live and t.state == "STOPPED") end)
  end,
  resume = function()
    -- Напомнили, что музыка играет. Если её успели остановить, не включаем.
    if told() then read() return done() end
    local r = simple("transport", "Play", "<Speed>1</Speed>", function(t) return t.state == "PLAYING" end)
    if not r.error then S.active = true; r.state = remote() end
    return r
  end,
  stop = function()
    -- Джарвис шлёт «стоп» всем источникам, даже если на WiiM играет чужая музыка. Чужую не трогаем.
    if not S.active then return done() end
    local t = read()
    if not t then return failed(OFFLINE) end
    if not t.ours and (t.id ~= "" or t.title ~= "") then S.active = false end
    if not S.active then return done() end
    let_go()
    local r = simple("transport", "Stop", nil, function(t) return t.state ~= "PLAYING" and t.state ~= "TRANSITIONING" end)
    if not r.error then S.active = false; r.state = remote() end
    return r
  end,
  next = function(a) return skip("Next", a.from or "gpt") end,
  prev = function(a) return skip("Previous", a.from or "gpt") end,
  seek = function(a)
    local n = math.max(0, math.floor(tonumber(a.pos or a.position or a.seconds) or 0))
    local target = string.format("%d:%02d:%02d", n // 3600, n % 3600 // 60, n % 60)
    if not call("transport", "Seek", "<Unit>REL_TIME</Unit><Target>" .. target .. "</Target>") then return failed(OFFLINE) end
    read()
    return done()
  end,
  state = function()
    if S.active and jarvis.now() - S.at > 2500 then read() end
    return { state = remote() }
  end,
  snapshot = function()
    if S.active and jarvis.now() - S.at > 2500 then read() end
    local list = jarvis.json.decode("[]")
    local here
    for i, t in ipairs(rows) do if t.id == S.cur.ID then here = i end end
    if S.active and here and not rows[here].live then
      for i = here + 1, #rows do
        list[#list + 1] = { ID = rows[i].id, Title = rows[i].title, Author = rows[i].artist, Duration = rows[i].duration }
      end
    end
    return { value = {
      source = "wiim", playing = S.active and S.playing, paused = S.active and S.paused, track = S.active and S.cur or {},
      pos = S.pos, dur = S.dur, next = list, history = jarvis.json.decode("[]"), liked_ids = jarvis.json.decode("[]"),
    } }
  end,
}

---------------------------------------------------------------- Громкость

local function volume_now()
  if video then return video.volume end
  local v = tonumber(field(call("volume", "GetVolume", "<Channel>Master</Channel>"), "CurrentVolume") or "")
  return v and math.floor(v)
end

local function put_volume(n)
  if video then return to_video("volume", n) end
  return call("volume", "SetVolume", "<Channel>Master</Channel><DesiredVolume>" .. n .. "</DesiredVolume>")
end

-- Пока человек говорит с Джарвисом, музыка тише: hush помнит обычный уровень (was) и временный (low).
local hush, hush_timer
local hushed_in -- за сколько секунд музыка стала тише в прошлый раз, для кнопки «Проверить»
local LAG = 1500 -- столько WiiM может называть прежний уровень после команды

local function forget()
  if hush_timer then jarvis.timers.cancel(hush_timer) end
  hush, hush_timer = nil, nil
end

local function unhush()
  if not hush then return end
  local now = volume_now()
  -- Связи нет: попробует таймер. Уровень уже другой: его поменял человек, не трогаем.
  if not now then hush.over = true return end
  if now ~= hush.low and not (now == hush.before and jarvis.now() - hush.at < LAG) then forget() return end
  if put_volume(hush.was) then forget() else hush.over = true end
end

-- Под музыку Джарвис принимает песню за голос и ждёт до 45 секунд. Столько мы не ждём.
-- Пока он думает или говорит, не трогаем. Слов человека плагин не слышит, только события разговора,
-- поэтому до первого ответа ждём чуть дольше: вопрос бывает длинным.
local FIRST, NEXT, PROMISE = 12000, 10000, 25000
local function hurry()
  if hush.busy or hush.closed or not jarvis.dialog.active() then return end
  local limit = not hush.told and FIRST or hush.told < 4000 and PROMISE or NEXT
  if jarvis.now() - hush.seen < limit then return end
  hush.closed = true
  -- Короткое «сейчас посмотрю»: поиск может ещё идти, даём договорить.
  jarvis.dialog.close({ now = limit ~= PROMISE })
end

-- Что сейчас делает Джарвис: думает, говорит или слушает.
local function track(ev)
  hush.seen = jarvis.now()
  if ev.type == "dialog.speaking_start" then hush.spoke = hush.seen
  elseif ev.type == "dialog.speaking_end" and hush.spoke then hush.told, hush.spoke = hush.seen - hush.spoke, nil end
  hush.busy = ev.type == "dialog.thinking" or ev.type == "dialog.speaking_start"
end

local function start_hush()
  local at = jarvis.now()
  if hush then hush.seen, hush.over, hush.closed = at, false, nil return end
  if video then return end -- ролик страница приглушает сама
  local share = tonumber(jarvis.settings.hush) or 30
  if share >= 100 or not origin() then return end
  if field(call("transport", "GetTransportInfo"), "CurrentTransportState") ~= "PLAYING" then return end
  local was = volume_now()
  local low = was and math.max(1, was * share // 100)
  if not was or low >= was or not put_volume(low) then return end
  hush = { was = was, before = was, low = low, at = jarvis.now(), seen = at }
  hushed_in = string.format("%.1f", (hush.at - at) / 1000)
  -- Страховка: конец разговора не пришёл или WiiM в тот миг не ответил.
  hush_timer = jarvis.timers.every(1000, function()
    if not hush then return end
    hurry()
    local ago = jarvis.now() - hush.seen
    if ago > 120000 then forget()
    elseif hush.over or (ago > 15000 and not jarvis.dialog.active()) then unhush() end
  end)
end

-- Обычный уровень, даже если сейчас временно тише.
local function level()
  local now = volume_now()
  if now and hush and (now == hush.low or (now == hush.before and jarvis.now() - hush.at < LAG)) then return hush.was end
  return now
end

local function set_level(n)
  n = math.max(0, math.min(100, n))
  if not put_volume(n) then return "WiiM не подтвердил громкость." end
  forget()
  -- Сразу после команды WiiM иногда ещё называет прежний уровень: переспрашиваем, прежде чем говорить об ошибке.
  local deadline = jarvis.now() + 1500
  repeat
    if volume_now() == n then return "Громкость " .. (video and "ролика " or "WiiM ") .. n .. ".", true end
  until jarvis.now() > deadline
  return "WiiM не подтвердил громкость."
end

-- Тихая запись с диска: пока она играет, громкость выше на t.gain, потом возвращается. Сколько прибавлено сейчас, помним и после перезапуска.
local lifted
local function lift(n)
  lifted = n
  jarvis.store.set("lift", n)
end
-- «Выключи музыку через полчаса»: в срок музыка не обрывается, а стихает. was — обычный уровень, low — нынешний.
local fade, fade_timer
local FADE = 120000
local function fade_off(back)
  local f = fade
  if fade_timer then jarvis.timers.cancel(fade_timer) end
  fade, fade_timer = nil, nil
  if not f or not back then return end
  if hush then hush.was = f.was return end
  -- Усилитель промолчал: пробуем ещё, иначе утром музыка включится совсем тихо.
  local function restore(tries)
    if fade or hush or put_volume(f.was) or tries == 0 then return end
    jarvis.timers.after(5000, function() restore(tries - 1) end)
  end
  restore(5)
end
local function fade_step()
  local f = fade
  if not f or f.at_work then return end
  -- Говорят с Джарвисом: ждём, пока закончат.
  if hush or jarvis.dialog.active() then f.till = f.till + 2000 return end
  f.at_work = true
  local now, t = volume_now(), read()
  if fade ~= f then return end
  f.at_work = false
  if not now or not t then return end -- усилитель промолчал: в следующий раз
  if now > f.low then return fade_off() end -- сделали громче: слушают, не выключаем
  f.low = now
  -- Между песнями усилитель на миг говорит «стоп»; выключили по-настоящему — затихать нечему.
  local playing = t.state == "PLAYING" or t.state == "TRANSITIONING"
  f.idle = playing and 0 or (f.idle or 0) + 1
  if f.idle > 2 then return fade_off(true) end
  if not playing then return end
  local left = f.till - jarvis.now()
  if left <= 0 then
    if not OPS.pause().error then fade_off(true) end
    return
  end
  local want = math.max(1, math.ceil(f.was * left / FADE))
  if want < now and put_volume(want) then f.low = want end
end
local function fade_out()
  if fade then return true end
  local t = not video and read()
  if not t or not (t.state == "PLAYING" or t.state == "TRANSITIONING") then return false end
  local now = level()
  if not now then return false end
  fade = { was = now, low = now, till = jarvis.now() + FADE }
  fade_timer = jarvis.timers.every(2000, fade_step)
  return true
end

lift_to = function(want)
  want = tonumber(want) or 0
  lifted = lifted or tonumber(jarvis.store.get("lift")) or 0
  local had = lifted
  if want == had or video then return end
  local now = fade and fade.was or level()
  if not now then return end
  local n = math.max(math.min(now, 1), math.min(100, now + want - had))
  if fade then fade.was = n elseif hush then hush.was = n elseif not put_volume(n) then return end
  lift(n - now + had)
end
-- Человек сам назвал уровень: он и останется, без прибавок до конца этого списка.
local function name_level(n)
  local text, fine = set_level(n)
  if fine and not video then
    if own then own.plain = true end
    if (lifted or tonumber(jarvis.store.get("lift")) or 0) ~= 0 then lift(0) end
  end
  return text
end

-- Команду для музыки выполнили: громкость возвращаем сразу, не дожидаясь конца разговора.
local LOUD = { play = true, play_liked = true, play_playlist = true, pause = true, resume = true, stop = true, next = true, prev = true }
local ON_VIDEO = { pause = "pause", resume = "resume", stop = "close" }
local function run(op, args)
  if video and op == "state" then return done() end
  if video and ON_VIDEO[op] then return to_video(ON_VIDEO[op]) and done() or failed("Планшет не ответил.") end
  if video and (op == "next" or op == "prev") then
    jarvis.plugins.call_async("screen-youtube", "youtube_control", { action = op == "next" and "next" or "previous" }, { timeout_ms = 14000 }, function() end)
    return done()
  end
  if fade and LOUD[op] then fade_off(true) end
  local r = OPS[op](args)
  if LOUD[op] and not r.error then unhush() end
  return r
end

local function music(req)
  if not OPS[req.op] then return failed("Команда не поддерживается.") end
  -- Состояние Джарвис спрашивает, только когда о музыке уже знает.
  if req.op == "state" then unseen, told_at = false, -1e9 end
  return run(req.op, type(req.args) == "table" and req.args or {})
end

-- Шаг «громче/тише». Одно и то же слово приходит до трёх раз и в любом порядке: от встроенного слуха
-- колонки (heard), готовой фразой (phrase) и от GPT (gpt). Помним каждое слово и кто о нём уже сообщил:
-- меняет громкость только первый, остальные лишь уточняют число, если его назвали.
local said = {}
local LATE = 12000 -- GPT пересказывает слово через несколько секунд, а два подряд — ещё позже
local SOON = 2000 -- колонка слышит сразу: позже это уже новое слово
local function step(dir, n, from)
  local now = level()
  if not now then return OFFLINE end
  -- Громче ста процентов ролик не станет, а своей громкостью планшет не делится.
  if video and dir > 0 and now >= 100 then return "Ролик уже на полной громкости. Прибавьте звук кнопкой на самом планшете." end
  local at, word = jarvis.now(), nil
  for i = #said, 1, -1 do
    local w = said[i]
    if at - w.at > LATE then
      table.remove(said, i)
    elseif w.dir == dir and not w[from] and (from ~= "heard" or at - w.at < SOON) then
      word = w -- самое раннее: пересказывают по порядку
    end
  end
  local by
  if word then
    word[from] = true
    if not n or n == word.by then return "Громкость " .. (video and "ролика " or "WiiM ") .. now .. "." end
    by = n - word.by
  else
    by = n or tonumber(jarvis.settings.step) or 5
    -- «Тише» без числа не выключает музыку совсем: у самого низа шаг меньше.
    if dir < 0 and not n then by = math.min(by, now // 2) end
  end
  local want = math.floor(now + dir * by)
  -- GPT называет шаг и сам, без просьбы: уточнение тоже не должно выключить музыку.
  if word and dir < 0 then want = math.max(want, math.min(now, 1)) end
  local text, fine = set_level(want)
  if fine then
    if word then word.by = n else said[#said + 1] = { at = at, dir = dir, by = by, was = now, [from] = true } end
  end
  return text
end

-- Колонка сама услышала «громче». Если на WiiM тихо, речь о голосе колонки: отвечаем, что не меняли.
local function heard_step(dir)
  local t = video or read()
  if not t or not (video or S.playing or S.paused) then return { changed = false } end
  local text = step(dir, nil, "heard")
  return { changed = (text:find("^Громкость ") or text:find("^Ролик ")) ~= nil, text = text }
end

-- Просили о голосе колонки, а не о музыке: последний такой шаг отменяем.
local function undo_step()
  local w = said[#said]
  if not w or not w.heard or jarvis.now() - w.at > LATE then return end
  said[#said] = nil
  set_level(w.was)
end

local function mute(on)
  if video then return to_video(on and "mute" or "unmute") and (on and "Звук ролика выключен." or "Звук ролика включён.") or "Планшет не ответил." end
  local want = on and "1" or "0"
  unhush()
  call("volume", "SetMute", "<Channel>Master</Channel><DesiredMute>" .. want .. "</DesiredMute>")
  local got = field(call("volume", "GetMute", "<Channel>Master</Channel>"), "CurrentMute")
  if not got then return OFFLINE end
  if got ~= want then return "WiiM не подтвердил." end
  return on and "Звук WiiM выключен." or "Звук WiiM включён."
end

local function place()
  if video or not S.active then return "" end
  if own then local r = own.list[own.at] return r.live and "" or r.by == "yandex" and SOURCES.yandex.name or "Домашний диск" end
  return tostring(S.cur.ID or ""):match("^%d+$") and "TIDAL" or ""
end
local function sound_now()
  local n = not video and S.active and S.cur.level
  return n and " Звук: " .. SOUND[n] .. "." or ""
end

local function playing_now()
  if video then return "На планшете " .. (video.state == "paused" and "на паузе " or "идёт ") .. "ролик «" .. video.title .. "»." end
  local t = read()
  if not t then return OFFLINE end
  if t.state ~= "PLAYING" and t.state ~= "TRANSITIONING" and not S.paused then return "На WiiM сейчас ничего не играет." end
  if t.title == "" then return S.paused and "WiiM на паузе." or "WiiM играет, но названия не сообщает." end
  if own and t.here and own.list[1].live then
    return (S.paused and "На паузе " or "Играет ") .. t.title .. (t.air and ". Сейчас в эфире: " .. t.air or "") .. "."
  end
  local name = (t.artist ~= "" and t.artist .. " — " or "") .. t.title
  local from = own and t.here and whence(own.list[own.at]) or place() == "TIDAL" and ", из TIDAL" or ""
  return (S.paused and "На паузе: " or "Играет: ") .. name .. from .. "."
end

-- Альбом и год его выхода: на такие вопросы GPT иначе идёт в интернет или молчит. Справку о песне берём один раз.
local about = {}
local function album_now()
  if video then return "" end
  local id, title = tostring(S.cur and S.cur.ID or ""), S.cur and S.cur.album or ""
  if not (S.playing or S.paused) then return "" end
  if own then
    local r = own.list[own.at]
    return not r.live and title ~= "" and " Альбом «" .. title .. "»" .. ((r.year or "") ~= "" and ", " .. r.year .. " год" or "") .. "." or ""
  end
  if about.id ~= id and id:match("^%d+$") then
    local r = jarvis.plugins.call("wiim-tidal", "wiim_tidal_about", { id = id }, { timeout_ms = 9000 })
    if r.ok and type(r.result) == "table" and not r.result.error then
      about = { id = id, album = r.result.album, year = r.result.year }
    end
  end
  local known = about.id == id and about or {}
  if (known.album or "") ~= "" then title = known.album end
  if title == "" then return "" end
  return " Альбом «" .. title .. "»" .. ((known.year or "") ~= "" and (", вышел в " .. known.year .. " году по данным TIDAL; это может быть сборник или переиздание") or ", год неизвестен") .. "."
end

-- То же «что играет», но полями, а не фразой: для «Экрана Джарвиса» на планшете.
local SHORT = { ["Яндекс Музыка"] = "Яндекс", ["Домашний диск"] = "Диск" } -- на планшете мало места
-- Цифры звука, как их назвал сам WiiM: без сжатия — биты и частота, сжатый — поток. Не назвал — пусто, не гадаем.
local function numbers()
  local h, n = S.cur.heard, S.cur.level
  if not h or not n then return "" end
  if n == 1 then return h.kbps > 0 and h.kbps .. " кбит/с" or "" end
  local rate = h.rate > 0 and (("%.1f"):format(h.rate / 1000):gsub("%.0$", ""):gsub("%.", ",")) .. " кГц"
  local bits = h.bits > 0 and h.bits .. " бит"
  return bits and rate and bits .. " · " .. rate or rate or ""
end
-- Диск отдаёт обложки маленькими, во весь экран они размыты. Такую же берём в TIDAL: тот же исполнитель и альбом.
-- Не нашлась — остаётся своя. Экран меняет картинку сам, как только придёт новый адрес.
local sharp, sharps = {}, 0
local function sharper()
  local r = own and own.list[own.at]
  if not r or r.live or r.by or (r.album or "") == "" or (r.artist or "") == "" then return nil end
  local who = r.artist:gsub("%s*[,;].*$", "") -- «Pink Floyd, Dick Parry»: гостей не считаем
  local key = who .. "\n" .. r.album
  if sharp[key] == nil then
    if sharps >= 200 then sharp, sharps = {}, 0 end
    sharp[key], sharps = false, sharps + 1
    jarvis.plugins.call_async("wiim-tidal", "wiim_tidal_about", { id = "", artist = who, album = r.album }, { timeout_ms = 12000 }, function(x)
      local d = x.ok and type(x.result) == "table" and x.result or {}
      if (d.cover or "") ~= "" then sharp[key] = d.cover end
    end)
  end
  return sharp[key] or nil
end
local function screen()
  if jarvis.now() - S.at > 2500 and not read() then return { error = OFFLINE } end
  local now = OPS.snapshot().value
  local on, next = S.playing or S.paused, jarvis.json.decode("[]")
  -- Песню включили в приложении или плагин только что обновили: TIDAL узнаём по адресу обложки.
  local from = place()
  if from == "" and not S.active and (S.cur.cover or ""):find("^https?://resources%.tidal%.com/") then from = "TIDAL" end
  for i = 1, math.min(3, #now.next) do next[i] = { title = now.next[i].Title, artist = now.next[i].Author } end
  return { playing = S.playing, paused = S.paused, title = on and S.cur.Title or "", artist = on and S.cur.Author or "",
    cover = on and (sharper() or S.cur.cover) or "", source = on and (SHORT[from] or from) or "", sound = on and SOUND[S.cur.level or 0] or "", numbers = on and numbers() or "", pos = S.pos, dur = S.dur, volume = level(), next = next }
end

local NUMBERS = {
  ["ноль"] = 0, ["один"] = 1, ["одну"] = 1, ["два"] = 2, ["две"] = 2, ["три"] = 3, ["четыре"] = 4, ["пять"] = 5,
  ["шесть"] = 6, ["семь"] = 7, ["восемь"] = 8, ["девять"] = 9, ["десять"] = 10, ["одиннадцать"] = 11,
  ["двенадцать"] = 12, ["тринадцать"] = 13, ["четырнадцать"] = 14, ["пятнадцать"] = 15, ["шестнадцать"] = 16,
  ["семнадцать"] = 17, ["восемнадцать"] = 18, ["девятнадцать"] = 19, ["двадцать"] = 20, ["тридцать"] = 30,
  ["сорок"] = 40, ["пятьдесят"] = 50, ["шестьдесят"] = 60, ["семьдесят"] = 70, ["восемьдесят"] = 80,
  ["девяносто"] = 90, ["сто"] = 100,
}
local FILLERS = {
  ["на"] = true, ["до"] = true, ["громкость"] = true, ["звук"] = true, ["музыку"] = true, ["музыки"] = true,
  ["чуть"] = true, ["немного"] = true, ["еще"] = true, ["пожалуйста"] = true, ["процентов"] = true, ["виим"] = true,
}

-- Число из хвоста фразы. Второе значение false, если в хвосте есть посторонние слова: фраза не про громкость.
local function number(text)
  local total, seen
  for w in text:gmatch("%S+") do
    local n = tonumber(w:match("^%d+$") or "") or NUMBERS[w]
    if n then
      if seen and not (total >= 20 and total % 10 == 0 and n < 10 and n > 0) then return nil, false end
      total, seen = (total or 0) + n, true
    elseif not FILLERS[w] then
      return nil, false
    end
  end
  return total, true
end

local EXACT = {
  ["какая громкость"] = function()
    local now = level()
    return now and "Громкость " .. (video and "ролика " or "WiiM ") .. now .. "." or OFFLINE
  end,
  ["выключи звук"] = function() return mute(true) end,
  ["включи звук"] = function() return mute(false) end,
  ["верни звук"] = function() return mute(false) end,
  ["что играет"] = playing_now,
  ["что сейчас играет"] = playing_now,
  ["что за песня"] = function() return playing_now() end,
}
-- Музыка, включённая не Джарвисом, а в приложении WiiM. Если на WiiM тихо, фразу разбирает сам Джарвис.
local function control(op, need, answer)
  return function()
    if video then return run(op, { from = "phrase" }).error or answer end
    local t = read()
    if not t or not t.state:find(need) then return nil end
    local r = run(op, { from = "phrase" })
    return r.error or answer
  end
end
EXACT["пауза"] = control("pause", "^PLAYING", "Пауза.")
EXACT["поставь на паузу"], EXACT["поставь музыку на паузу"] = EXACT["пауза"], EXACT["пауза"]
EXACT["останови музыку"], EXACT["выключи музыку"] = EXACT["пауза"], EXACT["пауза"]
EXACT["продолжи музыку"] = control("resume", "^PAUSED", "Продолжаю.")
EXACT["следующая песня"] = control("next", "^P", "Следующая.")
EXACT["следующий трек"] = EXACT["следующая песня"]
EXACT["предыдущая песня"] = control("prev", "^P", "Предыдущая.")
EXACT["предыдущий трек"] = EXACT["предыдущая песня"]
local STEPS = { ["громче"] = 1, ["сделай громче"] = 1, ["чуть громче"] = 1, ["тише"] = -1, ["сделай тише"] = -1, ["чуть тише"] = -1,
  ["прибавь"] = 1, ["погромче"] = 1, ["сделай погромче"] = 1, ["убавь"] = -1, ["потише"] = -1, ["сделай потише"] = -1 }
local SETS = { ["громкость"] = true, ["сделай громкость"] = true, ["поставь громкость"] = true }

local function voice_command(req)
  local text, phrase = jarvis.normalize(req.text or ""), req.phrase or ""
  local tail = trim(text:sub(#phrase + 1))
  local reply
  if EXACT[phrase] then
    if tail ~= "" and tail ~= "сейчас" and tail ~= "играет" and tail ~= "пожалуйста" then return { status = "declined" } end
    reply = EXACT[phrase]()
    if not reply then return { status = "declined" } end
  else
    local n, clean = number(tail)
    if not clean then return { status = "declined" } end
    if STEPS[phrase] then
      reply = step(STEPS[phrase], n, "phrase")
    elseif SETS[phrase] and n then
      if n > 100 then return { status = "failed", answer = "Громкость WiiM бывает от нуля до ста." } end
      reply = name_level(n)
    else
      return { status = "declined" }
    end
  end
  return { status = "handled", answer = reply }
end

-- Фраза без заранее известного начала (её передаёт плагин «Громче и тише»): ищем самое длинное своё.
local function phrase_command(text)
  text = jarvis.normalize(text)
  local best = ""
  for _, set in ipairs({ EXACT, STEPS, SETS }) do
    for key in pairs(set) do
      if #key > #best and (text == key or text:sub(1, #key + 1) == key .. " ") then best = key end
    end
  end
  if best == "" then return { status = "declined" } end
  return voice_command({ text = text, phrase = best })
end

---------------------------------------------------------------- Быстрый запуск

-- «Включи Стинга» запускаем сразу по расшифровке, не дожидаясь GPT: он решает ещё несколько секунд.
-- Берёмся, только если источник музыки уверен. Всё сомнительное и всё не про музыку остаётся Джарвису.
local VERBS = { ["включи"] = true, ["поставь"] = true, ["запусти"] = true, ["сыграй"] = true, ["врубай"] = true, ["вруби"] = true }
local LEADS = { ["джарвис"] = true, ["захар"] = true, ["эй"] = true, ["слушай"] = true, ["так"] = true, ["ну"] = true, ["пожалуйста"] = true }
local JOINS = { ["а"] = true, ["и"] = true, ["давай"] = true }
-- Начала слов: дом, сама колонка, просьбы без названия.
local NOT_MUSIC = {
  "свет", "ламп", "люстр", "торшер", "ночник", "подсвет", "гирлянд", "розетк", "чайник", "кондиционер", "обогрев", "отоплен",
  "радиатор", "батаре", "вентилятор", "увлажнит", "очистит", "пылесос", "телевизор", "телек", "тв", "приставк", "проектор",
  "колонк", "усилител", "виим", "wiim", "блютуз", "блютус", "bluetooth", "вайфай", "wifi", "интернет", "таймер", "будильник",
  "напомин", "радио", "подкаст", "новост", "погод", "видео", "фильм", "сериал", "мульт", "канал", "ютуб", "ютьюб", "youtube", "звук",
  "громк", "громч", "тише", "потише", "погромче", "микрофон", "режим", "сценар", "сигнализац", "камер", "двер", "ворот", "штор",
  "жалюзи", "кофе", "стирал", "посудомо", "духовк", "плит", "вытяжк", "бойлер", "насос", "полив", "алис", "что", "чего", "какую",
  "какой", "друг", "похож", "любим", "лайк", "мои", "мой", "мою", "мое", "плейлист", "подборк", "снова", "опять", "повтор", "сначала",
  "дальше", "следующ", "предыдущ", "пауз", "эту", "этот", "это", "ее", "его", "их", "ту", "тот", "то", "последн", "новинк", "новую", "новый", "новое", "случайн",
  "вперемешку", "сказк", "аудио", "книг", "игру", "игра", "экран", "через", "после", "когда", "если", "потом", "затем",
  "включи", "выключи", "сделай", "скажи", "расскажи", "поставь", "запусти", "напомни", "открой", "закрой",
}
-- Одни эти слова ещё не название.
local EMPTY = { ["музыку"] = true, ["музыка"] = true, ["песню"] = true, ["песни"] = true, ["трек"] = true, ["альбом"] = true, ["группу"] = true }

local function request(text)
  local all = {}
  for w in jarvis.norm(text):gmatch("%S+") do all[#all + 1] = w end
  -- «А включи… Джарвис, а включи, пожалуйста, Билана»: просьба начинается с последнего «включи», перед которым нет ничего, кроме обращений.
  local from
  for i, w in ipairs(all) do
    if VERBS[w] then from = i elseif not LEADS[w] and not JOINS[w] then break end
  end
  if not from then return nil end
  all = table.move(all, from + 1, #all, 1, {})
  while all[1] == "пожалуйста" do table.remove(all, 1) end
  if LEADS[all[#all] or ""] then all[#all] = nil end
  if all[1] == "музыку" and #all > 1 then table.remove(all, 1) end
  if #all == 0 or #all > 10 or (#all == 1 and EMPTY[all[1]]) then return nil end
  return table.concat(all, " ")
end

local function musical(rest)
  if split_best(rest) then return nil end -- сравнение долгое, это через GPT
  local source, name = split_source(rest)
  source = source or jarvis.settings.source or "disk"
  if source ~= (jarvis.settings.source or "disk") and source ~= "disk" then return nil end
  for w in name:gmatch("%S+") do
    for _, stop in ipairs(NOT_MUSIC) do
      if w == stop or (#stop > 6 and w:sub(1, #stop) == stop) then return nil end
    end
  end
  return name, source, (split_source(rest)) ~= nil
end

-- Просьба к сроку приходит без разговора. В разговоре «выключи музыку» выполняется сразу, как обычно.
local QUIET = { ["выключи музыку"] = true, ["останови музыку"] = true, ["поставь музыку на паузу"] = true, ["поставь на паузу"] = true, ["выключи музыку плавно"] = true }

local function quick(text)
  quick_done, declined = nil, nil
  if QUIET[jarvis.normalize(text)] and not jarvis.dialog.active() and origin() and fade_out() then
    return { handled = true, answer = "Музыка стихает." }
  end
  local asked = origin() and request(text)
  if not asked then return nil end
  local list = radio(asked)
  local name, source, chosen = musical(asked)
  if not name and not list then return nil end
  -- GPT успел раньше: просьба уже выполнена, второй раз не запускаем.
  if jarvis.now() - gpt_played < 1500 then return { handled = true, answer = "" } end
  local at = jarvis.now()
  local kind, rest = split_kind(name or "")
  if kind == "playlist" and not list then return nil end
  list = list or find(source, kind, rest, { sure = true }) or (source ~= "disk" and not chosen and find("disk", kind, rest, { strict = true, sure = true })) or nil
  if not list then
    declined = { at = jarvis.now(), name = rest }
    return nil
  end
  spent = {}
  lap("без GPT, поиск", at)
  if fade then fade_off(true) end
  local r = start(list)
  if not r.error then unhush() end
  quick_done = { at = jarvis.now(), result = r, asked = asked, first = list[1], list = list }
  -- Ответ пустой: Джарвис коротко звякнет, а не будет говорить поверх начавшейся песни.
  return { handled = true, answer = r.error or "", state = r.state }
end

---------------------------------------------------------------- Для Джарвиса

return {
  init = function()
    jarvis.status(origin() and "Готов" or "Укажите адрес WiiM")
    jarvis.timers.after(300, function() recall(3) end)
  end,
  configure = function()
    jarvis.status(origin() and "Готов" or "Укажите адрес WiiM")
    jarvis.timers.after(300, function() recall(3) end)
  end,
  -- Имя услышано (prob) или Джарвиса перебили: музыку тише. Разговор кончился: как было.
  on_event = function(ev)
    if ev.type == "dialog.ended" then
      -- «Джарвис, стоп»: Джарвис заканчивает разговор, а музыку не трогает. Человек ждёт, что она замолчит.
      if ev.reason == "stop" and origin() then
        local t = read()
        told_at = -1e9
        if t and t.state == "PLAYING" then OPS.pause() end
      end
      unhush()
      return
    end
    if hush then track(ev) end
    -- Позвали заново: всё, что скажут теперь, — новая просьба, а не повтор прежней.
    if ev.type == "dialog.listening" and ev.prob then skipped, last_play, quick_done, said = nil, nil, nil, {} end
    if ev.type == "dialog.listening" and (ev.prob or ev.source == "interrupt") then start_hush() end
  end,
  music = music,
  command = quick,
  voice_command = voice_command,
  tools = {
    {
      name = "wiim_quality",
      description = "Сравнивает качество звука песни, альбома или исполнителя в TIDAL, Яндекс Музыке и на домашнем диске. Ничего не включает. "
        .. "Если просят включить там, где звук лучше, вызывай не его, а play_music, и оставь в query слова «в лучшем качестве».",
      parameters = { type = "object", properties = { query = { type = "string", description = "Исполнитель и название." } }, required = { "query" } },
      handler = function(a) return quality(tostring(a.query or "")) end,
    },
    {
      name = "wiim_sound_level",
      description = "Громкость музыки на WiiM, от 0 до 100. Используй для любых просьб о громкости музыки. "
        .. "«Громче», «тише», «погромче», «потише» — тоже сюда (up или down), а не в music_control: он громкость не меняет и напрасно ответит, что музыка не играет. "
        .. "Громкость самой колонки меняй, только если человек прямо назвал колонку. Одна просьба — один вызов.",
      parameters = {
        type = "object",
        properties = {
          action = { type = "string", enum = { "get", "up", "down", "set", "mute", "unmute" } },
          value = { type = "integer", minimum = 0, maximum = 100, description = "Уровень для set. Для up и down — на сколько изменить." },
        },
        required = { "action" },
      },
      handler = function(a)
        if a.action == "video" then
          local began = not video and a.state == "playing"
          video = (a.state or "") ~= "" and { state = a.state, volume = tonumber(a.value) or 100, title = tostring(a.text or "") } or nil
          -- Ролик включили касанием: голос музыку уже остановил бы сам.
          if began then
            local t = read()
            if t and t.state == "PLAYING" then OPS.pause() end
          end
          return "OK"
        end
        if a.action == "undo" then undo_step() return "OK" end
        if a.action == "unseen" then
          local t = unseen and read()
          local now = t and S.active and (t.state == "PLAYING" and "playing" or t.state:find("^PAUSED") and "paused")
          if now then told_at = jarvis.now() end
          return now or ""
        end
        if a.action == "phrase" then return phrase_command(tostring(a.text or "")) end
        local n = tonumber(a.value)
        if n and (n < 0 or n > 100 or n % 1 ~= 0) then return "Громкость WiiM бывает от нуля до ста." end
        n = n and math.floor(n)
        if a.action == "get" then return EXACT["какая громкость"]() end
        if a.action == "mute" then return mute(true) end
        if a.action == "unmute" then return mute(false) end
        if a.action == "set" then return n and name_level(n) or "Назовите уровень громкости." end
        local dir = a.action == "up" and 1 or a.action == "down" and -1
        -- На «сделай громче» без числа GPT присылает value = 0. Это «не названо», а не «на ноль»: иначе шаг отменялся.
        if n == 0 then n = nil end
        if dir then return a.heard == true and heard_step(dir) or step(dir, n, "gpt") end
        return "Непонятная команда громкости."
      end,
    },
    {
      name = "wiim_now",
      description = "Что сейчас играет на WiiM: исполнитель, песня, откуда она (TIDAL, Яндекс Музыка, домашний диск), альбом и год его выхода. "
        .. "Вызывай на любой вопрос о текущей песне: кто поёт, откуда песня, какой альбом, какого года. Интернет для этого не нужен.",
      parameters = { type = "object", properties = {} },
      handler = function(a) return a.screen and screen() or playing_now() .. album_now() .. sound_now() end,
    },
  },
  panel_action = function(req)
    if req.action ~= "check" then return { message = "Неизвестное действие." } end
    if not origin() then return { message = "Сначала укажите адрес WiiM." } end
    local now = level()
    local last = #spent > 0 and " Последний запуск, секунды: " .. table.concat(spent, ", ") .. "." or ""
    if hushed_in then last = last .. " Музыка стала тише за " .. hushed_in .. "." end
    local h = read() and S.active and S.cur.heard
    if S.active and (S.playing or S.paused) then
      last = " Сейчас: " .. (place() ~= "" and place() or "музыка") .. (S.cur.level and ", " .. SOUND[S.cur.level] or "")
        .. (h and " (" .. h.rate .. " Гц, " .. h.bits .. " бит, " .. h.kbps .. " кбит/с" .. (h.word ~= "" and ", " .. h.word or "") .. ")" or ", о качестве WiiM не сообщает") .. "." .. last
    end
    return { message = now and ("WiiM на связи. Громкость " .. now .. "." .. last) or OFFLINE }
  end,
}
