-- Readers for each addon's saved data, turning it into plain tables the model can use.
local U = require("util")
local CBOR = require("cbor")

local S = {}

-- Item names from QuestieDB's baked TOC ("## X-Item-<id>-S: <base64 CBOR>", field 1 = name).
-- Returns { [itemID] = name }. Missing file -> empty table.
function S.questieItemNames(tocPath)
    local names = {}
    local f = io.open(tocPath, "rb")
    if not f then
        return names
    end
    for line in f:lines() do
        local id, b64 = line:match("^## X%-Item%-(%d+)%-S: ([%w%+/=]+)")
        if id then
            local row = CBOR.decode(U.base64decode(b64))
            if type(row) == "table" and type(row[1]) == "string" then
                names[tonumber(id)] = row[1]
            end
        end
    end
    f:close()
    return names
end

-- Auctionator: { prices = { [itemID] = { now = copper, days = { { day, low, high, available } } } },
--               vendor = { [itemID] = copper } }. Uses the realm with most items.
S.SCAN_DAY_0 = os.time({ year = 2020, month = 1, day = 1, hour = 0 })

-- One Auctionator-shaped price book ({ [dbKey] = { l, h, a, m } }) as { [itemID] = { now, days, seenAt } }
function S.priceBook(book)
    local prices = {}
    for key, e in pairs(book or {}) do
        local id = tonumber(key)
        if id and type(e) == "table" then
            local days = {}
            for day, high in pairs(e.h or {}) do
                local d = tonumber(day)
                if d then
                    days[#days + 1] = { day = d, low = (e.l or {})[day] or high, high = high, available = (e.a or {})[day] }
                end
            end
            table.sort(days, function(a, b) return a.day < b.day end)
            prices[id] = { now = e.m, days = days, seenAt = e.t }
        end
    end
    return prices
end

function S.auctionator(env)
    local out = { prices = {}, vendor = {}, books = {} }
    if not env then
        return out
    end
    local best, bestN
    for realm, data in pairs(env.AUCTIONATOR_PRICE_DATABASE or {}) do
        if realm ~= "__dbversion" then
            local db = type(data) == "string" and CBOR.decode(data) or data
            if type(db) == "table" then
                out.books[realm] = S.priceBook(db)
                local n = 0
                for _ in pairs(db) do n = n + 1 end
                if not bestN or n > bestN then
                    best, bestN = db, n
                end
            end
        end
    end
    out.prices = S.priceBook(best)
    for key, price in pairs(env.AUCTIONATOR_VENDOR_PRICE_CACHE or {}) do
        local id = tonumber(key)
        if id and type(price) == "number" then
            out.vendor[id] = math.floor(price + 0.5)
        end
    end
    return out
end

-- Ledger Link's own books (LedgerLinkDB.books[realm][side][dbKey]), kept apart from Auctionator's.
-- Returns { books = { [realm] = { [side] = priceBook } }, legacy = priceBook|nil (the old unkeyed
-- LedgerLinkDB.neutral, which unmigrated files still carry), visits = { { t, kind, zone, realm, faction } },
-- last, mode } or nil when there's nothing. Visits from before realm/faction were saved have neither.
function S.ledger(env)
    local d = env and env.LedgerLinkDB
    if type(d) ~= "table" then return nil end
    local books, any = {}, false
    for realm, sides in pairs(type(d.books) == "table" and d.books or {}) do
        if type(sides) == "table" then
            for side, book in pairs(sides) do
                local pb = S.priceBook(book)
                if next(pb) then
                    books[realm] = books[realm] or {}
                    books[realm][side] = pb
                    any = true
                end
            end
        end
    end
    local legacy = S.priceBook(d.neutral)
    if not next(legacy) then legacy = nil end
    local visits = {}
    for _, v in ipairs(d.visits or {}) do
        if type(v) == "table" and v.t then
            -- a blank realm (GetRealmName() on Forever since 2026-11-21) is no realm, like visits saved before realms
            local realm = v.realm ~= "" and v.realm or nil
            visits[#visits + 1] = { t = v.t, kind = v.kind, zone = v.zone, realm = realm, faction = v.faction }
        end
    end
    if not any and not legacy and #visits == 0 then return nil end
    return { books = books, legacy = legacy, visits = visits, last = d.neutralLast, mode = d.neutralMode }
end

function S.timeToDay(t)
    return math.floor((t - S.SCAN_DAY_0) / 86400)
end

function S.dayToTime(day)
    return S.SCAN_DAY_0 + day * 86400
end

-- MuddyBoots log line: "t|played|mapID|x|y|kind|args..."
function S.parseLogLine(line)
    local f = U.split(line, "|")
    local e = {
        t = tonumber(f[1]),
        played = tonumber(f[2]),
        map = tonumber(f[3]),
        x = tonumber(f[4]),
        y = tonumber(f[5]),
        kind = f[6] or "?",
        args = {},
    }
    for i = 7, #f do
        e.args[#e.args + 1] = f[i]
    end
    return e
end

function S.parseLog(log)
    local events = {}
    for _, line in ipairs(log or {}) do
        if type(line) == "string" then
            local e = S.parseLogLine(line)
            if e.t then
                events[#events + 1] = e
            end
        end
    end
    table.sort(events, function(a, b) return a.t < b.t end)
    return events
end

-- One character's journey from Logbook (ours) and MuddyBoots, in the shape the model reads (MuddyBoots' shape:
-- { char, counts, log, sessions, snap, trail }). Logbook takes over at lb.since: MuddyBoots' lines, sessions and
-- trail from before then are kept, the rest comes from Logbook. Counters are Logbook's plus the MuddyBoots
-- baseline it copied at its first login (records such as the longest fight take the larger). Either may be nil.
S.MAX_COUNTERS = { longest = true, hardest = true, bestDps = true, biggest = true }

local function lineTime(line)
    return type(line) == "string" and tonumber(line:match("^(%d+)")) or nil
end

function S.mergeJournal(lb, mb)
    if type(lb) ~= "table" then return mb end
    local since = tonumber(lb.since) or math.huge
    -- without MuddyBoots' file, the copy of its older history Logbook keeps (LogbookCharDB.history)
    if type(mb) ~= "table" and type(lb.history) == "table" then mb = lb.history end
    mb = type(mb) == "table" and mb or {}
    local out = { char = {}, counts = {}, log = {}, sessions = {}, snap = {}, trail = { v = 1, chunks = {} },
        since = lb.since, source = mb.log and "Logbook + MuddyBoots" or "Logbook" }
    for k, v in pairs(mb.char or {}) do out.char[k] = v end
    for k, v in pairs(lb.char or {}) do out.char[k] = v end
    -- levels never go down: an older Logbook could save level 1 from a logout to the character list
    out.char.level = math.max(tonumber(lb.char and lb.char.level) or 0, tonumber(mb.char and mb.char.level) or 0)
    if out.char.level == 0 then out.char.level = nil end
    out.char.first = (mb.char and mb.char.first) or (lb.baseline and lb.baseline.first) or (lb.char and lb.char.first)
    -- MuddyBoots' flight lines (tx, tl) also stay after Logbook's start, until Logbook's first flight line:
    -- Logbook only began recording flights later
    local firstFlight = math.huge
    for _, line in ipairs(lb.log or {}) do
        if type(line) == "string" and line:match("^[^|]*|[^|]*|[^|]*|[^|]*|[^|]*|fl|") then
            firstFlight = lineTime(line) or firstFlight
            break
        end
    end
    for _, line in ipairs(mb.log or {}) do
        local t = lineTime(line)
        if t and (t < since or (t < firstFlight and line:match("^[^|]*|[^|]*|[^|]*|[^|]*|[^|]*|t[xl]|"))) then
            out.log[#out.log + 1] = line
        end
    end
    local kept = #out.log
    for _, line in ipairs(lb.log or {}) do out.log[#out.log + 1] = line end
    if kept > 0 and #lb.log > 0 and (lineTime(out.log[kept]) or 0) > (lineTime(out.log[kept + 1]) or 0) then
        -- MuddyBoots' flight lines from after Logbook's start: put everything back in time order (stable)
        local order = {}
        for i, line in ipairs(out.log) do order[i] = { t = lineTime(line) or 0, i = i, line = line } end
        table.sort(order, function(x, y) return x.t < y.t or (x.t == y.t and x.i < y.i) end)
        for i, o in ipairs(order) do out.log[i] = o.line end
    end
    for _, s in ipairs(mb.sessions or {}) do
        if type(s) == "table" and (s.start or 0) < since then out.sessions[#out.sessions + 1] = s end
    end
    for _, s in ipairs(lb.sessions or {}) do out.sessions[#out.sessions + 1] = s end
    for lvl, s in pairs(mb.snap or {}) do out.snap[lvl] = s end
    for lvl, s in pairs(lb.snap or {}) do out.snap[lvl] = s end
    for _, c in ipairs(mb.trail and mb.trail.chunks or {}) do
        if type(c) == "table" and (tonumber(c.t) or 0) < since then out.trail.chunks[#out.trail.chunks + 1] = c end
    end
    for _, c in ipairs(lb.trail and lb.trail.chunks or {}) do out.trail.chunks[#out.trail.chunks + 1] = c end
    local function add(src)
        for group, list in pairs(src or {}) do
            if type(list) == "table" then
                local dst = out.counts[group] or {}
                out.counts[group] = dst
                for k, v in pairs(list) do
                    if type(v) == "number" then
                        if S.MAX_COUNTERS[k] then
                            dst[k] = math.max(dst[k] or v, v)
                        else
                            dst[k] = (dst[k] or 0) + v
                        end
                    end
                end
            end
        end
    end
    add(lb.baseline and lb.baseline.counts)
    add(lb.counts)
    return out
end

-- Every character's account row ({ [guid] = { name, realm, level, money, played, lastSeen, ... } }): Logbook's
-- where it has one (field by field, the newer row wins), MuddyBoots' otherwise
function S.mergeAccountChars(lbDB, mbDB)
    local out = {}
    for guid, c in pairs(mbDB and mbDB.chars or {}) do
        if type(c) == "table" then out[guid] = c end
    end
    for guid, c in pairs(lbDB and lbDB.chars or {}) do
        if type(c) == "table" then
            local old = out[guid]
            local level = math.max(tonumber(c.level) or 0, tonumber(old and old.level) or 0)
            if old and (old.lastSeen or 0) > (c.lastSeen or 0) then
                local row = {}
                for k, v in pairs(c) do row[k] = v end
                for k, v in pairs(old) do row[k] = v end
                out[guid] = row
            else
                local row = {}
                for k, v in pairs(old or {}) do row[k] = v end
                for k, v in pairs(c) do row[k] = v end
                out[guid] = row
            end
            if level > 0 then out[guid].level = level end
        end
    end
    return next(out) and out or nil
end

-- A .toc's "## Key: value" header as { Title, Notes, Version, ... }, or nil when the file is missing. Reads only
-- the header (QuestieDB's toc carries megabytes of item data after it). Colour codes are stripped from values.
function S.tocMeta(path)
    local f = io.open(path, "rb")
    if not f then return nil end
    local meta, n = {}, 0
    for line in f:lines() do
        n = n + 1
        local k, v = line:match("^##%s*([%w%-_]+)%s*:%s*(.-)%s*$")
        if k then
            if not k:match("^X%-Item%-") then
                meta[k] = v:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
            end
        elseif line:match("%S") and not line:match("^#") then
            break
        end
        if n > 200 then break end
    end
    f:close()
    return meta
end

-- A character's AddOns.txt ("Name: enabled" / "Name: disabled") as { [name] = true | false }. An addon that
-- isn't listed has never been switched off there, so it's enabled.
function S.addonStates(text)
    local out = {}
    for name, state in (text or ""):gmatch("([^\r\n:]+):%s*(%a+)") do
        out[name] = state == "enabled"
    end
    return out
end

-- Windows-1252 bytes for U+0080..U+009F's stand-ins (the letters 1252 keeps where Latin-1 has control codes)
local CP1252 = { [0x20AC] = 0x80, [0x201A] = 0x82, [0x0192] = 0x83, [0x201E] = 0x84, [0x2026] = 0x85, [0x2020] = 0x86,
    [0x2021] = 0x87, [0x02C6] = 0x88, [0x2030] = 0x89, [0x0160] = 0x8A, [0x2039] = 0x8B, [0x0152] = 0x8C,
    [0x017D] = 0x8E, [0x2018] = 0x91, [0x2019] = 0x92, [0x201C] = 0x93, [0x201D] = 0x94, [0x2022] = 0x95,
    [0x2013] = 0x96, [0x2014] = 0x97, [0x02DC] = 0x98, [0x2122] = 0x99, [0x0161] = 0x9A, [0x203A] = 0x9B,
    [0x0153] = 0x9C, [0x017E] = 0x9E, [0x0178] = 0x9F }

-- UTF-16LE text -> its lines, each as { utf8 = ..., ansi = ... } (ansi: the Windows-1252 spelling, "?" for a
-- character 1252 doesn't have)
function S.utf16Lines(raw)
    local lines, u8, an = {}, {}, {}
    local function flush()
        if #u8 > 0 then lines[#lines + 1] = { utf8 = table.concat(u8), ansi = table.concat(an) } end
        u8, an = {}, {}
    end
    local i = 1
    if raw:sub(1, 2) == "\255\254" then i = 3 end   -- byte order mark
    while i + 1 <= #raw do
        local cp = raw:byte(i) + raw:byte(i + 1) * 256
        i = i + 2
        if cp >= 0xD800 and cp <= 0xDBFF and i + 1 <= #raw then   -- surrogate pair
            local lo = raw:byte(i) + raw:byte(i + 1) * 256
            if lo >= 0xDC00 and lo <= 0xDFFF then
                cp = 0x10000 + (cp - 0xD800) * 0x400 + (lo - 0xDC00)
                i = i + 2
            end
        end
        if cp == 10 then
            flush()
        elseif cp ~= 13 then
            u8[#u8 + 1] = utf8.char(cp)
            local b = cp < 0x80 and cp or (cp >= 0xA0 and cp <= 0xFF) and cp or CP1252[cp]
            an[#an + 1] = b and string.char(b) or "?"
        end
    end
    flush()
    return lines
end

-- Lists the sub-directories of a folder, sorted, spelled the way io.open takes them. Overridable in tests.
-- Windows also returns { [that spelling] = the UTF-8 name }: a name with an accent ("Bäd-Weather") is one byte
-- string for io.open (the ANSI codepage, 1252), another in plain dir's output (the console's, 850) and a third
-- in the combat log and the page (UTF-8). `cmd /u` writes UTF-16 whatever the codepages, so both are made from it.
function S.listDirs(path)
    local out = {}
    if package.config:sub(1, 1) ~= "\\" then
        local p = io.popen('find "' .. path .. '" -mindepth 1 -maxdepth 1 -type d -exec basename {} \\; 2>/dev/null')
        if p then
            for name in p:lines() do
                if name ~= "" then out[#out + 1] = name end
            end
            p:close()
        end
        table.sort(out)
        return out
    end
    local shown = {}
    local tmp = os.tmpname()
    os.execute('cmd /u /c dir "' .. path:gsub("/", "\\") .. '" /b /ad > "' .. tmp .. '" 2>nul')
    local fh = io.open(tmp, "rb")
    if fh then
        local raw = fh:read("a") or ""
        fh:close()
        for _, line in ipairs(S.utf16Lines(raw)) do
            out[#out + 1] = line.ansi
            shown[line.ansi] = line.utf8
        end
    end
    os.remove(tmp)
    table.sort(out)
    return out, shown
end

return S
