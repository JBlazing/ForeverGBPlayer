-- Link cable: two players' emulators swap serial bytes over addon whispers on this addon's
-- own prefix (FGBLink). The invite, the accept popup, the leave message and the send queue
-- are all in this file (the WoW side, at the bottom); no other addon is needed.
--
-- A real cable moves a byte in about 1 ms. A whisper takes a few hundred, so instead of
-- running in lockstep each emulator pauses while it waits for the other:
--   * A Game Boy that starts a transfer on its own clock ("master") stops until the other
--     side's byte comes back. Its game time doesn't move, so the game's timeouts never fire.
--   * A Game Boy waiting on the other's clock ("slave") keeps running, except during a burst
--     of bytes (one arrived in the last BURST seconds), when it pauses until the next one.
--   * A byte that arrives before the other game is waiting for it is held for HOLD seconds.
--     If the game still isn't waiting, the sender reads 0xFF, as with nothing plugged in.
-- So link features that swap a few hundred bytes (trades, turn-based battles) work, slowly.
-- Games that swap a byte every frame (action multiplayer) can't keep up.
--
-- Messages (after the session's "<sub>~<session id>~"):
--   B~seq~hh   I clocked transfer seq (counting up from 1 per session) and sent byte hh
--   Z~seq~hh   my byte for your transfer seq
--   H~title    the game I'm running now ("" = none)
-- Lost whispers: the master sends B again every RESEND seconds with the same seq, and the
-- other side answers a repeated seq with the reply it already gave.

local format = string.format

ForeverGBPlayer = ForeverGBPlayer or {}

local HOLD = 1.0      -- seconds an early byte waits for the game to start listening
local BURST = 2.0     -- seconds a listening Game Boy pauses after each byte, waiting for the next
local RESEND = 4.0    -- seconds before a master sends its byte again
local GIVE_UP = 30.0  -- seconds before a master gives up and reads 0xFF

------------------------------------------------------------------------------
-- The byte exchange, independent of WoW (tools/test_link.py drives two of these).
--   port = NewLinkPort({ send = function(sub, a, b) end, now = function() return seconds end,
--                        note = function(event, ...) end })   -- optional, for chat messages
--   port.Attach(core | nil)   the running emulator, or nil when none is running
--   port.Receive(sub, a, b)   a B or Z message from the other side
--   port.Tick()               call often (every WoW frame): resends and time-outs
--   port.Holding()            true while the emulator should not run this frame
------------------------------------------------------------------------------
function ForeverGBPlayer.NewLinkPort(io)
    local send, now = io.send, io.now
    local note = io.note or function() end
    local port = {}
    local core
    local outSeq = 0       -- our last master transfer
    local pending          -- { seq, byte, sent, first } while our transfer waits
    local inSeq, inReply = 0, nil -- the last transfer of theirs we answered, and our answer
    local held             -- { seq, byte, until } their byte, waiting for our game to listen
    local burstUntil = 0
    local stats = { out = 0, inn = 0, resent = 0, missed = 0 }
    port.stats = stats

    local function hex(b) return format("%02x", b) end

    local function reply(seq, byte)
        inSeq, inReply = seq, byte
        send("Z", seq, hex(byte))
    end

    -- Their clock moved a byte into our game; ours goes back to them.
    local function swap(seq, byte)
        local state, mine = core.SerialState()
        reply(seq, mine)
        core.SerialDone(byte)
        if state == "master" then
            -- Both sides started a transfer at once: each one gets the other's byte, and
            -- their answer to ours (when it comes) is ignored.
            pending = nil
        end
        burstUntil = now() + BURST
        stats.inn = stats.inn + 1
    end

    local hooks = {}
    function hooks.Master(byte)
        outSeq = outSeq + 1
        local t = now()
        pending = { seq = outSeq, byte = byte, sent = t, first = t }
        stats.out = stats.out + 1
        send("B", outSeq, hex(byte))
    end
    function hooks.Slave()
        if held then
            local h = held
            held = nil
            swap(h.seq, h.byte)
        end
    end

    function port.Attach(c)
        if c == core then return end
        if core then core.SetSerialPort(nil) end
        core, pending = c, nil
        if held then
            reply(held.seq, 0xFF)
            held = nil
        end
        burstUntil = 0
        if core then core.SetSerialPort(hooks) end
    end

    function port.Receive(sub, a, b)
        local seq, byte = tonumber(a), tonumber(b or "", 16)
        if not seq or not byte or byte < 0 or byte > 255 or seq % 1 ~= 0 then return end
        if sub == "Z" then
            if pending and pending.seq == seq and core then
                pending = nil
                core.SerialDone(byte)
            end
            return
        end
        if sub ~= "B" then return end
        if seq <= inSeq then
            if seq == inSeq and inReply then send("Z", seq, hex(inReply)) end -- our answer was lost
            return
        end
        if held then
            if held.seq == seq then return end -- a resend of the byte we're already holding
            reply(held.seq, 0xFF)           -- they moved on without it
            held = nil
        end
        if not core then
            reply(seq, 0xFF) -- no game running: nothing on the end of the cable
            stats.missed = stats.missed + 1
            return
        end
        if core.SerialState() then
            swap(seq, byte)
        else
            held = { seq = seq, byte = byte, ["until"] = now() + HOLD }
        end
    end

    function port.Tick()
        local t = now()
        if held and t >= held["until"] then
            reply(held.seq, 0xFF)
            held = nil
            stats.missed = stats.missed + 1
        end
        if pending then
            if t - pending.first >= GIVE_UP then
                pending = nil
                if core then core.SerialDone(0xFF) end
                note("timeout")
            elseif t - pending.sent >= RESEND then
                pending.sent = t
                stats.resent = stats.resent + 1
                send("B", pending.seq, hex(pending.byte))
            end
        end
    end

    function port.Holding()
        if not core then return false end
        local state = core.SerialState()
        if state == "master" then return true end
        return state == "slave" and now() < burstUntil
    end

    function port.Waiting() return pending ~= nil end

    return port
end

------------------------------------------------------------------------------
-- The WoW side: invite someone, then a session carries the port's messages as addon
-- whispers on our own prefix. No other addon is needed, only ForeverGBPlayer on both ends.
--
-- Every message is "<sub>~<session id>[~...]":
--   I~sid~title  link invite (title = the game I'm playing, may be "")
--   A~sid~title  invite accepted          N~sid  invite declined (or I'm busy)
--   L~sid        unplugged / invite cancelled
--   B, Z, H      the port's messages (see the top of this file)
------------------------------------------------------------------------------
local PREFIX = "|cff88c070ForeverGB|r: "
local function Print(...) print(PREFIX .. format(...)) end

local Link = { available = false }
ForeverGBPlayer.Link = Link

local CHAT = C_ChatInfo
local SendAddon = CHAT and CHAT.SendAddonMessage or SendAddonMessage
local RegisterPrefix = CHAT and CHAT.RegisterAddonMessagePrefix or RegisterAddonMessagePrefix

if not (SendAddon and RegisterPrefix and CreateFrame) then
    -- Not in a WoW client that has addon messages (e.g. the offline test harness).
    function Link.Command() Print("the link cable isn't available in this client.") end
    function Link.CoreChanged() end
    function Link.Holding() return false end
    function Link.Status() return nil end
    return
end
Link.available = true

local MSG_PREFIX = "FGBLink"
local GAP = 0.1          -- seconds between queued whispers
local RETRY = 1.0        -- seconds before retrying a whisper the client throttled
local INVITE_TIMEOUT = 60
RegisterPrefix(MSG_PREFIX)

local session          -- { foe = "Name-Realm", id = sid }
local inviteOut        -- { to, id, t } our invite, waiting for an answer
local inviteIn         -- { from, id, title } their invite, waiting for us
local port, peerGame

local function myRealm()
    return (GetNormalizedRealmName and GetNormalizedRealmName()) or (GetRealmName and GetRealmName() or ""):gsub("[%s%-]", "")
end
local function full(n) -- "Name" / "Name-Realm" -> "Name-Realm"
    if not n or n == "" then return nil end
    if n:find("-", 1, true) then return n end
    local realm = myRealm()
    return realm ~= "" and (n .. "-" .. realm) or n
end
local function same(a, b)
    a, b = full(a), full(b)
    return a ~= nil and b ~= nil and a:lower() == b:lower()
end
local function short(n)
    if not n then return "?" end
    return Ambiguate and Ambiguate(n, "short") or (n:match("^[^-]+") or n)
end

local function playing() -- the emulator that is running right now, or nil
    local P = ForeverGBPlayer.play
    local running = ForeverGBPlayer.IsRunning and ForeverGBPlayer.IsRunning()
    return running and P and P.core or nil
end
local function title(core)
    core = core or playing()
    local t = core and (core.rom.title ~= "" and core.rom.title or core.rom.name) or ""
    return (t:gsub("[~|]", ""))
end
local function refresh()
    if ForeverGBPlayer.UpdateTitle then ForeverGBPlayer.UpdateTitle() end
end
local function newId() return format("%06x", math.random(0, 0xFFFFFF)) end

------------------------------------------------------------------------------
-- Outgoing whisper queue: one message every GAP seconds, retried when throttled.
------------------------------------------------------------------------------
local queue, qHead, qTail, nextSend = {}, 1, 0, 0
local frame = CreateFrame("Frame")

local function sent(result)
    -- Older clients return a boolean, newer ones Enum.SendAddonMessageResult (0 = success).
    if result == nil or result == true or result == 0 then return true end
    return false
end

local function pump()
    local t = GetTime()
    while qHead <= qTail and t >= nextSend do
        local m = queue[qHead]
        if sent(SendAddon(MSG_PREFIX, m.text, "WHISPER", m.to)) then
            queue[qHead] = nil
            qHead = qHead + 1
            nextSend = t + GAP
        else
            m.tries = m.tries + 1
            if m.tries >= 5 then -- give up; the port resends bytes on its own
                queue[qHead] = nil
                qHead = qHead + 1
            end
            nextSend = t + RETRY
        end
    end
end

local function whisper(to, ...)
    qTail = qTail + 1
    queue[qTail] = { to = to, text = table.concat({ ... }, "~"), tries = 0 }
    pump()
end

------------------------------------------------------------------------------
-- Recent link partners, newest first, in ForeverGBPlayerDB.linkRecent (full names).
------------------------------------------------------------------------------
local RECENT_MAX = 10
local function recentList()
    ForeverGBPlayerDB = ForeverGBPlayerDB or {}
    if type(ForeverGBPlayerDB.linkRecent) ~= "table" then ForeverGBPlayerDB.linkRecent = {} end
    return ForeverGBPlayerDB.linkRecent
end
local function remember(name)
    name = full(name)
    if not name then return end
    local list = recentList()
    for i = #list, 1, -1 do
        if type(list[i]) ~= "string" or same(list[i], name) then table.remove(list, i) end
    end
    table.insert(list, 1, name)
    while #list > RECENT_MAX do list[#list] = nil end
end

------------------------------------------------------------------------------
-- Sessions
------------------------------------------------------------------------------
local function announce()
    if session then whisper(session.foe, "H", session.id, title()) end
end

local function connect(foe, id)
    session = { foe = full(foe), id = id }
    inviteOut, inviteIn = nil, nil
    remember(foe)
    if StaticPopup_Hide then StaticPopup_Hide("FGB_LINK_INVITE") end
    port = ForeverGBPlayer.NewLinkPort({
        send = function(sub, a, b) if session then whisper(session.foe, sub, session.id, a, b) end end,
        now = GetTime,
        note = function(event)
            if event == "timeout" and session then
                Print("%s didn't answer for 30 seconds - that transfer read 0xFF. /fgb link off to unplug.",
                    short(session.foe))
            end
        end,
    })
    port.Attach(playing())
    peerGame = nil
    announce()
    refresh()
    Print("link cable connected to %s. Start the link feature in both games; transfers are slow.", short(foe))
end

local function disconnect(tell)
    if not session then return false end
    if tell then whisper(session.foe, "L", session.id) end
    if port then port.Attach(nil) end
    session, port, peerGame = nil, nil, nil
    refresh()
    return true
end

local function accept()
    local inv = inviteIn
    if not inv then return end
    if session then disconnect(true) end
    whisper(inv.from, "A", inv.id, title())
    connect(inv.from, inv.id)
end

local function decline()
    local inv = inviteIn
    if not inv then return end
    inviteIn = nil
    whisper(inv.from, "N", inv.id)
    Print("declined %s's link cable.", short(inv.from))
end

if StaticPopupDialogs then
    StaticPopupDialogs["FGB_LINK_INVITE"] = {
        text = "%s wants to plug a Game Boy link cable into your game.%s",
        button1 = ACCEPT or "Accept",
        button2 = DECLINE or "Decline",
        OnAccept = function() accept() end,
        OnCancel = function(_, _, reason) if reason ~= "override" then decline() end end,
        timeout = INVITE_TIMEOUT,
        whileDead = true,
        hideOnEscape = true,
        preferredIndex = 3,
    }
end

local function onMessage(text, sender)
    local sub, id, rest = text:match("^(%u)~(%x+)~?(.*)$")
    if not sub then return end
    if sub == "I" then
        rest = rest:gsub("|", "")
        if session or inviteIn then return whisper(sender, "N", id) end
        if inviteOut and same(inviteOut.to, sender) then
            -- We both asked each other at once: both sides go with the lower id.
            if inviteOut.id < id then return end -- they'll accept ours
            inviteIn = { from = sender, id = id, title = rest }
            return accept()
        end
        inviteIn = { from = sender, id = id, title = rest }
        local extra = rest ~= "" and ("\n(They're playing " .. rest .. ".)") or ""
        Print("%s wants to link up%s. /fgb link %s to accept, /fgb link off to decline.",
            short(sender), rest ~= "" and (" (playing " .. rest .. ")") or "", short(sender))
        if StaticPopup_Show then StaticPopup_Show("FGB_LINK_INVITE", short(sender), extra) end
        return
    end
    if sub == "A" then
        if inviteOut and inviteOut.id == id and same(inviteOut.to, sender) then
            if session then disconnect(true) end
            connect(sender, id)
            if rest ~= "" then peerGame = (rest:gsub("|", "")) end
        end
        return
    end
    if sub == "N" then
        if inviteOut and inviteOut.id == id and same(inviteOut.to, sender) then
            inviteOut = nil
            Print("%s didn't take the link cable (declined, busy, or no ForeverGBPlayer).", short(sender))
        end
        return
    end
    if sub == "L" then
        if inviteIn and inviteIn.id == id and same(inviteIn.from, sender) then
            inviteIn = nil
            if StaticPopup_Hide then StaticPopup_Hide("FGB_LINK_INVITE") end
            Print("%s cancelled the link request.", short(sender))
        elseif session and session.id == id and same(session.foe, sender) then
            disconnect(false)
            Print("%s unplugged the link cable.", short(sender))
        end
        return
    end
    -- The port's messages: only from our partner, for this session.
    if not (session and port and session.id == id and same(session.foe, sender)) then return end
    if sub == "H" then
        rest = rest:gsub("|", "")
        local was = peerGame
        peerGame = rest
        local mine = title()
        if rest == "" then
            if was and was ~= "" then Print("%s stopped their game.", short(sender)) end
        elseif rest ~= was then
            Print("%s is playing %s%s", short(sender), rest,
                (mine ~= "" and mine ~= rest) and (" - you're playing " .. mine) or ".")
        end
        refresh()
    elseif sub == "B" or sub == "Z" then
        local a, b = rest:match("^(%d+)~(%x%x)$")
        if a then port.Receive(sub, a, b) end
    end
end

frame:RegisterEvent("CHAT_MSG_ADDON")
frame:RegisterEvent("PLAYER_LOGOUT")
frame:SetScript("OnEvent", function(_, event, prefix, text, channel, sender)
    if event == "PLAYER_LOGOUT" then
        -- Tell the other player (the session doesn't survive a /reload). Sent directly:
        -- the queue won't get another frame.
        if session then SendAddon(MSG_PREFIX, "L~" .. session.id, "WHISPER", session.foe) end
        if inviteOut then SendAddon(MSG_PREFIX, "L~" .. inviteOut.id, "WHISPER", inviteOut.to) end
        return
    end
    if prefix ~= MSG_PREFIX or channel ~= "WHISPER" or not sender then return end
    onMessage(text, sender)
end)
frame:SetScript("OnUpdate", function()
    pump()
    if port then port.Tick() end
    if inviteOut and GetTime() - inviteOut.t > INVITE_TIMEOUT then
        whisper(inviteOut.to, "L", inviteOut.id)
        Print("%s didn't answer the link request.", short(inviteOut.to))
        inviteOut = nil
    end
end)

------------------------------------------------------------------------------
-- What ForeverGBPlayer.lua calls
------------------------------------------------------------------------------

-- The emulator started, switched game or stopped.
function Link.CoreChanged()
    if not port then return end
    port.Attach(playing())
    announce()
end

-- True while the emulator should skip running this frame (waiting on the other side).
function Link.Holding() return port ~= nil and port.Holding() end

-- Short text for the window's title bar, or nil when not linked.
function Link.Status()
    if not session then return nil end
    if port and port.Waiting() then return "|cff66ccffLink: waiting for " .. short(session.foe) .. "|r" end
    return "|cff66ccffLinked: " .. short(session.foe) .. "|r"
end

function Link.Command(arg)
    local word = (arg or ""):match("^(%S*)") or ""
    local lw = word:lower()
    if lw == "off" or lw == "unplug" or lw == "stop" then
        if inviteIn then
            decline()
            if StaticPopup_Hide then StaticPopup_Hide("FGB_LINK_INVITE") end
            return
        end
        if inviteOut then
            whisper(inviteOut.to, "L", inviteOut.id)
            inviteOut = nil
            return Print("link request cancelled.")
        end
        if not disconnect(true) then return Print("no link cable plugged in.") end
        return Print("link cable unplugged.")
    end
    if word == "" then
        if not session then
            if inviteOut then return Print("waiting for %s to accept the link.", short(inviteOut.to)) end
            if inviteIn then return Print("%s wants to link up: /fgb link %s to accept.", short(inviteIn.from), short(inviteIn.from)) end
            return Print("not linked. /fgb link <name> asks another player to link up.")
        end
        local st = port and port.stats or {}
        return Print("linked with %s%s - bytes sent %d, received %d, resent %d, unanswered %d",
            short(session.foe), peerGame and peerGame ~= "" and (" (playing " .. peerGame .. ")") or "",
            st.out or 0, st.inn or 0, st.resent or 0, st.missed or 0)
    end
    if inviteIn and same(inviteIn.from, word) then return accept() end
    if session then return Print("already linked with %s - /fgb link off first.", short(session.foe)) end
    if inviteOut then whisper(inviteOut.to, "L", inviteOut.id) end
    local to = full(word)
    inviteOut = { to = to, id = newId(), t = GetTime() }
    whisper(to, "I", inviteOut.id, title())
    remember(to)
    Print("asked %s to link up. They need ForeverGBPlayer too.", short(to))
end

------------------------------------------------------------------------------
-- Partner picker: the window's Link button opens it. Tabs list recent partners and the
-- friends and guild members who are online; clicking a name sends the invite.
------------------------------------------------------------------------------
local PK_W, PK_ROW_H, PK_VISIBLE = 300, 30, 9
local picker -- { frame, scroll, content, empty, rows, tabs, tab, offset, contentH }

local function myName()
    return full(UnitName and UnitName("player") or nil)
end

-- Each entry: { name = "Name-Realm", info = "60 Mage - Stormwind" }
local function friendEntries()
    local out, seen, me = {}, {}, myName()
    local function add(name, info)
        name = full(name)
        if not name or same(name, me) or seen[name:lower()] then return end
        seen[name:lower()] = true
        out[#out + 1] = { name = name, info = info }
    end
    local FL = C_FriendList
    if FL and FL.GetNumFriends and FL.GetFriendInfoByIndex then
        for i = 1, FL.GetNumFriends() or 0 do
            local f = FL.GetFriendInfoByIndex(i)
            if f and f.connected and f.name then
                add(f.name, format("%s %s - %s", f.level or "?", f.className or "", f.area or ""))
            end
        end
    elseif GetNumFriends and GetFriendInfo then
        for i = 1, GetNumFriends() or 0 do
            local name, level, class, area, connected = GetFriendInfo(i)
            if connected and name then add(name, format("%s %s - %s", level or "?", class or "", area or "")) end
        end
    end
    -- Battle.net friends logged in to this same WoW version.
    local BN = C_BattleNet
    if BN and BN.GetFriendAccountInfo and BNGetNumFriends then
        for i = 1, BNGetNumFriends() or 0 do
            local ok, acct = pcall(BN.GetFriendAccountInfo, i)
            local g = ok and acct and acct.gameAccountInfo
            if g and g.isOnline and g.clientProgram == (BNET_CLIENT_WOW or "WoW") and g.characterName
                and (not WOW_PROJECT_ID or g.wowProjectID == WOW_PROJECT_ID) then
                local realm = g.realmName and g.realmName:gsub("[%s%-]", "") or ""
                add(realm ~= "" and (g.characterName .. "-" .. realm) or g.characterName,
                    format("%s %s - %s (%s)", g.characterLevel or "?", g.className or "", g.areaName or "",
                        acct.accountName or "Battle.net"))
            end
        end
    end
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
    return out
end

local function guildEntries()
    local out, me = {}, myName()
    if not (IsInGuild and IsInGuild() and GetNumGuildMembers and GetGuildRosterInfo) then return out end
    for i = 1, GetNumGuildMembers() or 0 do
        local name, rank, _, level, class, zone, _, _, online = GetGuildRosterInfo(i)
        if online and name and not same(name, me) then
            out[#out + 1] = { name = full(name), info = format("%s %s - %s (%s)", level or "?", class or "", zone or "", rank or "") }
        end
    end
    table.sort(out, function(a, b) return a.name:lower() < b.name:lower() end)
    return out
end

local function recentEntries()
    local out = {}
    for _, name in ipairs(recentList()) do out[#out + 1] = { name = name, info = "" } end
    return out
end

local TABS = {
    { key = "recent", label = "Recent", list = recentEntries,
      empty = "Nobody yet. People you link with (or ask) show up here." },
    { key = "friends", label = "Friends", list = friendEntries,
      empty = "None of your friends are online in this version of WoW." },
    { key = "guild", label = "Guild", list = guildEntries,
      empty = "No other guild members are online (or you're not in a guild)." },
}

local function requestRosters()
    if C_FriendList and C_FriendList.ShowFriends then C_FriendList.ShowFriends() elseif ShowFriends then ShowFriends() end
    if IsInGuild and IsInGuild() then
        if C_GuildInfo and C_GuildInfo.GuildRoster then C_GuildInfo.GuildRoster() elseif GuildRoster then GuildRoster() end
    end
end

local function pickerScroll(offset)
    local maxOffset = math.max(0, picker.contentH - picker.scroll.viewH)
    picker.offset = math.max(0, math.min(maxOffset, offset))
    picker.scroll:SetVerticalScroll(picker.offset)
end

local function pickerRow(i)
    local row = picker.rows[i]
    if row then return row end
    row = CreateFrame("Button", nil, picker.content)
    row:SetSize(PK_W - 12, PK_ROW_H - 2)
    row:SetPoint("TOPLEFT", picker.content, "TOPLEFT", 0, -(i - 1) * PK_ROW_H)
    row:RegisterForClicks("LeftButtonUp")
    local bg = row:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(row)
    bg:SetColorTexture(1, 1, 1, i % 2 == 0 and 0.04 or 0.08)
    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints(row)
    hl:SetColorTexture(0.53, 0.75, 0.44, 0.3)
    row:SetHighlightTexture(hl)
    row.name = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    row.name:SetPoint("TOPLEFT", row, "TOPLEFT", 8, -3)
    row.name:SetJustifyH("LEFT")
    row.info = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.info:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 8, 3)
    row.info:SetJustifyH("LEFT")
    row:SetScript("OnClick", function(self)
        picker.frame:Hide()
        Link.Command(self.who)
    end)
    picker.rows[i] = row
    return row
end

local function fillPicker()
    if not picker then return end
    local tab
    for _, t in ipairs(TABS) do
        if t.key == picker.tab then tab = t end
        local b = picker.tabs[t.key]
        if t.key == picker.tab then b:Disable() else b:Enable() end
    end
    local entries = tab.list()
    for i, e in ipairs(entries) do
        local row = pickerRow(i)
        row.who = e.name
        local realm = e.name:match("%-(.+)$")
        local other = realm and realm:lower() ~= myRealm():lower()
        row.name:SetText((e.name:match("^[^-]+") or e.name) .. (other and ("  |cff888888" .. realm .. "|r") or ""))
        row.info:SetText(e.info or "")
        row:Show()
    end
    for i = #entries + 1, #picker.rows do picker.rows[i]:Hide() end
    picker.empty:SetText(tab.empty)
    if #entries == 0 then picker.empty:Show() else picker.empty:Hide() end
    picker.contentH = #entries * PK_ROW_H
    picker.content:SetHeight(math.max(picker.contentH, picker.scroll.viewH))
    pickerScroll(picker.offset or 0)
end

local function buildPicker()
    local f = CreateFrame("Frame", "ForeverGBPlayerLinkPicker", UIParent)
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetSize(PK_W, 62 + PK_ROW_H * PK_VISIBLE + 36)
    f:SetPoint("CENTER")
    f:Hide()
    if type(UISpecialFrames) == "table" then table.insert(UISpecialFrames, "ForeverGBPlayerLinkPicker") end

    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(f)
    bg:SetColorTexture(0, 0, 0, 0.9)

    local titleFs = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    titleFs:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -9)
    titleFs:SetText("Link cable - who to link with?")

    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", f, "TOPRIGHT", 2, 2)
    close:SetScript("OnClick", function() f:Hide() end)

    local tabs, tabW = {}, math.floor((PK_W - 12 - 8) / #TABS)
    for i, t in ipairs(TABS) do
        local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        b:SetSize(tabW, 22)
        b:SetPoint("TOPLEFT", f, "TOPLEFT", 6 + (i - 1) * (tabW + 4), -30)
        b:SetText(t.label)
        b:SetScript("OnClick", function()
            picker.tab, picker.offset = t.key, 0
            requestRosters()
            fillPicker()
        end)
        tabs[t.key] = b
    end

    local scroll = CreateFrame("ScrollFrame", nil, f)
    scroll:SetPoint("TOPLEFT", f, "TOPLEFT", 6, -58)
    scroll.viewH = PK_ROW_H * PK_VISIBLE
    scroll:SetSize(PK_W - 12, scroll.viewH)
    local content = CreateFrame("Frame", nil, scroll)
    content:SetSize(PK_W - 12, scroll.viewH)
    scroll:SetScrollChild(content)
    scroll:EnableMouseWheel(true)
    scroll:SetScript("OnMouseWheel", function(_, delta) pickerScroll(picker.offset - delta * PK_ROW_H * 2) end)

    local empty = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    empty:SetPoint("TOPLEFT", f, "TOPLEFT", 14, -68)
    empty:SetWidth(PK_W - 28)
    empty:SetJustifyH("LEFT")

    local typeName = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    typeName:SetSize(PK_W - 12, 24)
    typeName:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 6, 7)
    typeName:SetText("Type a name...")
    typeName:SetScript("OnClick", function()
        f:Hide()
        if StaticPopup_Show then StaticPopup_Show("FGB_LINK_NAME") end
    end)

    -- Friend and guild lists arrive from the server a moment after they're asked for.
    f:RegisterEvent("FRIENDLIST_UPDATE")
    f:RegisterEvent("GUILD_ROSTER_UPDATE")
    f:RegisterEvent("BN_FRIEND_INFO_CHANGED")
    f:SetScript("OnEvent", function() if f:IsShown() then fillPicker() end end)

    picker = { frame = f, scroll = scroll, content = content, empty = empty, rows = {}, tabs = tabs,
               offset = 0, contentH = 0 }
end

function Link.ShowPicker()
    if not picker then buildPicker() end
    requestRosters()
    if not picker.tab then
        picker.tab = #recentList() > 0 and "recent" or (#friendEntries() > 0 and "friends") or "guild"
    end
    picker.offset = 0
    fillPicker()
    picker.frame:Show()
end

function Link.TogglePicker()
    if picker and picker.frame:IsShown() then picker.frame:Hide() else Link.ShowPicker() end
end
