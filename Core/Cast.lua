--[[ WellMet — the cast button, the key press, and what happens after the cast.

One secure button, `WellMetCast`. A key press (or `/click WellMetCast`) fires its
PreClick: out of combat we discover who is around, pick the best target
(Core/Select.lua) and set the button's `spell` / `unit` attributes, and the secure
click that follows casts it. Attributes can't change in combat, so in combat the
press just says so.

Afterwards the cast events tell us what happened: UNIT_SPELLCAST_SENT confirms an
attempt (the target goes into the "just tried" memory, so the next press moves on),
and UI_ERROR_MESSAGE (out of range, line of sight, a stronger buff already there)
puts that target on a longer skip.
]]

local ADDON, ns = ...
if not ns.supported then return end      -- this class has no buffs: WellMet does nothing
local WM = ns.WM

local BUTTON_NAME = "WellMetCast"
local CLICK_ACTION = "CLICK " .. BUTTON_NAME .. ":LeftButton"

local TRIED_SECONDS    = 8     -- skip someone we just cast on (until the aura shows)
local FAILED_SECONDS   = 5     -- out of range: people move
local LOS_SECONDS      = 5     -- line of sight: people move around corners
local RETRY_WINDOW     = 30    -- a line-of-sight / range failure gets one free retry; a second one within this long skips them
local QUEUE_WINDOW     = 0.4   -- a press this close to the end of the cooldown goes through (the game queues it)
local STRONGER_SECONDS = 300   -- a stronger buff from someone else is already on them
local BLIND_SECONDS    = 120   -- battleground mode: a buffed player is left alone this long (buffs can't be read there)
local DEBOUNCE         = 0.15

----------------------------------------------------------------------
-- The secure button (created at load so the binding / macro always finds it)
----------------------------------------------------------------------
local button = CreateFrame("Button", BUTTON_NAME, UIParent, "SecureActionButtonTemplate")
button:SetSize(1, 1)
button:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", -64, -64)
button:SetAlpha(0)
button:RegisterForClicks("AnyDown", "AnyUp")
ns.castButton = button

local lastPress = 0

local function clearArm(b)
	b:SetAttribute("type", nil)
	b:SetAttribute("spell", nil)
	b:SetAttribute("unit", nil)
	b:SetAttribute("macrotext", nil)
end

-- The buff names for the "Nobody nearby needs ..." message. A stack caster only lists buffs that are
-- switched on for at least one target class in a section that is on.
local function names(caster)
	local list = {}
	for _, key in ipairs(caster.order) do
		local buff = caster.buffs[key]
		local used = false
		for _, sectionKey in ipairs(ns.SECTIONS) do
			local section = WM.db[sectionKey]
			if section.enabled and not (buff.partyOnly and sectionKey == "others") then
				for _, class in ipairs(ns.TargetClasses) do
					if caster.mode == "stack" then
						used = used or ns.StackEnabled(buff, class, section.stack)
					else
						for _, k in ipairs(ns.PrioList(section, class)) do used = used or k == key end
					end
				end
			end
		end
		if used then list[#list + 1] = buff.name end
	end
	return table.concat(list, " / ")
end

-- Called from PreClick. `b` is the secure button.
-- `fromMacro`: the click was an up with no down before it, i.e. a `/click WellMetCast` macro.
function WM:OnPress(b, fromMacro)
	local now = GetTime()
	if now - lastPress < DEBOUNCE then
		WM:Log("press ignored: debounce (second event for the same press)")
		return
	end
	lastPress = now

	if InCombatLockdown() then
		WM:Note("Can't buff in combat.")
		WM:Log("press blocked: in combat")
		return
	end
	clearArm(b)

	if UnitOnTaxi("player") or IsFlying() then
		WM:Note("Not while flying.")
		WM:Log("press blocked: flying / on taxi")
		return
	end
	if IsMounted() and not WM.db.allowMounted then
		WM:Note("Dismount first (casting would dismount you). You can change this in /wellmet.")
		WM:Log("press blocked: mounted")
		return
	end

	local cands, rejected, info = ns.Discovery.Discover()
	local ctx = { now = now, settings = WM.db, caster = WM.caster, probe = ns.Probe, requests = ns.Requests.Active(), back = ns.BuffBack.Active(now) }
	local best, skipped = ns.Select.Pick(cands, ctx)
	-- /wellmet ranktest: the person and rank come from the test, not from the buff rules
	local test, testWhy
	if ns.RankTest.active then
		test, testWhy = ns.RankTest.Next(cands)
		best = test and { cand = test.cand, buff = test.buff, dist = math.huge, note = "rank test, level " .. test.level } or nil
	end
	WM.lastPick = { best = best, skipped = skipped, rejected = rejected, info = info, at = now, cands = cands }

	if not best and ns.RankTest.active then
		WM:Note("Rank test: " .. ns.SafeStr(testWhy) .. ". (/wellmet ranktest report shows what was tested; /wellmet ranktest turns it off.)")
		WM:Log("press: rank test has nobody to try:", testWhy)
		return
	end
	if not best then
		local list = names(WM.caster)
		local msg = (list ~= "") and ("Nobody nearby needs " .. list .. ".") or "Nothing needs buffing right now."
		if ns.BlindMode() then
			msg = "Battleground: everyone in range was buffed in the last " .. BLIND_SECONDS / 60 .. " minutes."
		elseif not ns.AurasReadable() then
			msg = "Buff info is restricted right now (combat or an encounter), so WellMet can't tell who needs a buff."
		elseif WM.db.others.enabled and ns.Discovery.NameplatesOn() == false then
			msg = msg .. " Friendly player nameplates are OFF, so only your group can be found (turn them on in /wellmet)."
		end
		WM:Note(msg)
		WM:Log("press: no target.", #cands, "candidates,", #skipped, "skipped,", info.nameplates, "nameplates")
		return
	end

	local cand, buff = best.cand, best.buff
	-- Mashing the key during the global cooldown only produces "Spell is not ready yet" and re-targets for nothing,
	-- so do nothing until the cooldown is nearly over.
	local wait = ns.CooldownLeft(buff)
	if wait and wait > QUEUE_WINDOW then
		WM:Log("press ignored:", buff.name, "is on cooldown", string.format("(%.1fs left)", wait))
		return
	end
	if cand.fullName and fromMacro then
		-- Strangers are targeted by a secure macro, and the client won't run a macro from inside
		-- a `/click` macro (a bound key works). Say so instead of silently doing nothing.
		WM:Note("Strangers can only be buffed with the bound key, not a /click macro. Group members still work from the macro.")
		WM:Log("press blocked: stranger " .. ns.SafeStr(cand.name) .. " from a /click macro")
		return
	end
	-- A target too low level for your highest rank gets a lower one (the name alone always casts the highest).
	local level = UnitLevel(cand.unit)
	local rank = test and test.rank or ns.RankFor(buff, level, cand.key)
	local ranks = ns.Ranks(buff.name)
	local rankLevel = rank and rank.level or (ranks[1] and ranks[1].level)
	if rank and not test then
		WM:Log("rank: target level " .. ns.SafeStr(level) .. " is too low for " .. buff.name .. " " .. ns.SafeStr(ranks[1] and ranks[1].sub) .. ", casting " .. ns.SafeStr(rank.sub) .. " (id " .. rank.id .. ")")
	end
	if cand.fullName then
		-- A `nameplateN` unit token can't be cast on or targeted from here: the client silently
		-- drops it (no event, no error), as a spell attribute, a [@nameplateN] conditional and
		-- /target nameplateN alike. Strangers are targeted by their full name instead (the way
		-- NearbyBuff does it); /cleartarget first so a failed lookup can't cast on your old target.
		b:SetAttribute("type", "macro")
		b:SetAttribute("macrotext", "/stopmacro [combat]\n/cleartarget\n/targetexact " .. cand.fullName
			.. "\n/cast [@target,exists,help,nodead] " .. buff.name .. (rank and rank.sub and rank.sub ~= "" and ("(" .. rank.sub .. ")") or ""))
	else
		b:SetAttribute("type", "spell")
		b:SetAttribute("spell", rank and rank.id or buff.name)      -- by id for a lower rank; CastSpellByID takes the id
		b:SetAttribute("unit", cand.unit)
	end
	-- the macro above puts this stranger in your target slot; that is not "a target you picked", so remember it
	ns.addonTarget = cand.fullName and { guid = cand.guid, at = now } or ns.addonTarget
	WM.pending = { key = cand.key, spell = buff.name, unit = cand.unit, name = cand.name, at = now,
		guid = cand.guid, fullName = cand.fullName, class = cand.class, level = level,
		stranger = cand.tier == 2 and not (UnitInParty(cand.unit) or UnitInRaid(cand.unit)) or false, rankLevel = rankLevel, test = test and true or nil, testLevel = test and test.level or nil,
		blind = best.blind }
	WM:Log("press: armed", buff.name, "on", cand.name, "(" .. cand.unit .. ",", "tier " .. cand.tier .. ",",
		"dist " .. ns.SafeStr(best.dist ~= math.huge and best.dist or "?") .. ")" .. (best.note and (" - " .. best.note) or ""))
end

-- A bound key sends down then up; `/click WellMetCast` sends only up. The secure handler
-- acts on key-down only when `useOnKeyDown` is true (SecureTemplates.lua), so we set it per
-- click: act on a down, ignore the up that follows it, act on an up that has no down before.
local keyIsDown = false
button:SetScript("PreClick", function(self, mouseButton, down)
	WM:Log("click: PreClick", ns.SafeStr(mouseButton), "down=" .. ns.SafeStr(down))
	local previousDown = keyIsDown
	local release = (not down) and previousDown
	keyIsDown = down and true or false
	if not InCombatLockdown() then self:SetAttribute("useOnKeyDown", (down or release) and true or false) end
	if release then
		WM:Log("click: key release after a down press, ignored")
		return
	end
	WM:OnPress(self, not down)      -- an up that isn't the end of a key press = /click macro
end)
-- After the secure handler ran: what it was armed with (type nil = nothing will cast)
button:SetScript("PostClick", function(self, mouseButton, down)
	WM:Log("click: PostClick", ns.SafeStr(mouseButton), "down=" .. ns.SafeStr(down),
		"type=" .. ns.SafeStr(self:GetAttribute("type")), "spell=" .. ns.SafeStr(self:GetAttribute("spell")),
		"unit=" .. ns.SafeStr(self:GetAttribute("unit")), "macro=" .. ns.SafeStr(self:GetAttribute("macrotext")))
	if self:GetAttribute("macrotext") then
		C_Timer.After(0.3, function()
			WM:Log("click: +0.3s target exists=" .. ns.SafeStr(UnitExists("target")), "name=" .. ns.SafeStr(UnitName("target")),
				"casting=" .. ns.SafeStr((UnitCastingInfo("player"))))
		end)
	end
	local unit, spell = self:GetAttribute("unit"), self:GetAttribute("spell")
	if not unit and self:GetAttribute("macrotext") then
		local text = self:GetAttribute("macrotext")
		unit, spell = "target", text:match("/cast %[[^%]]*%] ([^\n]+)")
	end
	if unit and spell then
		WM:Log("click: state", "exists=" .. ns.SafeStr(UnitExists(unit)), "visible=" .. ns.SafeStr(UnitIsVisible(unit)),
			"inRange=" .. ns.SafeStr(C_Spell.IsSpellInRange(spell, unit)), "usable=" .. ns.SafeStr((C_Spell.IsSpellUsable(spell))),
			"targeting=" .. ns.SafeStr(SpellIsTargeting()), "gcd=" .. ns.SafeStr((C_Spell.GetSpellCooldown(spell) or {}).duration))
	end
	-- The action has run by now. Disarm, so a later press in combat (when attributes can't be changed, and
	-- OnPress refuses) cannot repeat a stale cast on a stale unit.
	if not InCombatLockdown() then clearArm(self) end
end)

----------------------------------------------------------------------
-- After the cast
----------------------------------------------------------------------
local function failureKind(message)
	if message == nil then return nil end
	if message == _G.SPELL_FAILED_AURA_BOUNCED then return "stronger" end
	if _G.SPELL_FAILED_LOWLEVEL and message == _G.SPELL_FAILED_LOWLEVEL then return "lowlevel" end
	if type(message) == "string" and not issecretvalue(message) and message:lower():find("low level", 1, true) then return "lowlevel" end
	if message == _G.SPELL_FAILED_LINE_OF_SIGHT or message == _G.SPELL_FAILED_VISION_OBSCURED then return "los" end
	if message == _G.SPELL_FAILED_OUT_OF_RANGE or message == _G.ERR_OUT_OF_RANGE then return "range" end
	return nil
end
ns.FailureKind = failureKind

local castFrame = CreateFrame("Frame")
ns.castFrame = castFrame

local function pendingRecent()
	local p = WM.pending
	if p and GetTime() - p.at < 4 then return p end
end
ns.PendingRecent = pendingRecent

local function onSent(_, _, castGUID, spellID)
	local p = pendingRecent()
	if not p or ns.SpellName(spellID) ~= p.spell then return end
	p.sent, p.castGUID = true, castGUID
	ns.Select.Mark(p.key, p.spell, TRIED_SECONDS)
	ns.BuffBack.Forget(p.key)
	WM:Log("cast sent:", p.spell, "->", p.name)
end

local function onSucceeded(_, castGUID)
	local p = WM.pending
	if not p or not p.sent or p.castGUID ~= castGUID then return end
	if p.test then ns.RankTest.Accepted(p) end
	WM:Note("Buffed " .. ns.SafeStr(p.name) .. " with " .. p.spell .. ".")
	WM:Log("cast ok:", p.spell, "->", p.name)
	ns.Select.Succeeded(p.key, p.spell)
	-- battleground mode: the new buff can't be seen on them, so remember them for longer than the usual few seconds
	if p.blind then ns.Select.Mark(p.key, p.spell, BLIND_SECONDS) end
	WM.pending = nil
	if not p.test then ns.BuffAsk.Maybe(p) end
end

local function onError(_, message)
	local p = pendingRecent()
	local kind = failureKind(message)
	if p and p.test and message ~= nil then
		-- the rank test records every failure, known or not: an unknown message is how the game's real wording is learned
		ns.RankTest.Failed(p, message, kind)
		WM.pending = nil
		return
	end
	if not p or not kind then return end
	local seconds = FAILED_SECONDS
	if kind == "lowlevel" then
		-- the rank was too high for them: remember that, and let the next press try the next rank down
		local lower = false
		for _, rank in ipairs(ns.Ranks(p.spell)) do
			if p.rankLevel and rank.level < p.rankLevel then lower = true end
			if rank.level == p.rankLevel then ns.RankRefused(p.key, p.spell, rank) end
		end
		if lower then
			ns.Select.Mark(p.key, p.spell, 0)
			WM:Log("cast failed:", ns.SafeStr(message), "-> a lower rank of " .. p.spell .. " will be tried on " .. ns.SafeStr(p.name))
			WM.pending = nil
			return
		end
		seconds = STRONGER_SECONDS
	elseif kind == "stronger" then
		seconds = STRONGER_SECONDS
	else
		if kind == "los" then seconds = LOS_SECONDS end
		-- the first line-of-sight / range failure is free: let the next press try them again
		if not ns.Select.RetryUsed(p.key, p.spell, GetTime(), RETRY_WINDOW) then
			ns.Select.Mark(p.key, p.spell, 0)
			WM:Log("cast failed:", ns.SafeStr(message), "-> " .. ns.SafeStr(p.name) .. " may be tried once more")
			WM.pending = nil
			return
		end
	end
	ns.Select.Mark(p.key, p.spell, seconds)
	WM:Log("cast failed:", ns.SafeStr(message), "-> skipping", p.name, "for", seconds .. "s")
	WM.pending = nil
end

function ns.SpellName(spellID)
	return spellID and C_Spell.GetSpellName(spellID) or nil
end

castFrame:SetScript("OnEvent", function(_, event, ...)
	if event == "UNIT_SPELLCAST_SENT" then
		local _, target, castGUID, spellID = ...
		onSent(target, nil, castGUID, spellID)
	elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
		local _, castGUID = ...
		onSucceeded(nil, castGUID)
	elseif event == "UI_ERROR_MESSAGE" then
		local errorType, message = ...
		if pendingRecent() then WM:Log("evt UI_ERROR_MESSAGE", ns.SafeStr(errorType), ns.SafeStr(message)) end
		onError(nil, message)
	elseif event == "PLAYER_TARGET_CHANGED" then
		local at = ns.addonTarget
		if at and GetTime() - at.at > 1 then
			local same = pcall(function() assert(UnitGUID("target") == at.guid) end)     -- anything else: you changed target yourself
			if not same then ns.addonTarget = nil end
		end
		if pendingRecent() then WM:Log("evt PLAYER_TARGET_CHANGED exists=" .. ns.SafeStr(UnitExists("target")), "name=" .. ns.SafeStr(UnitName("target"))) end
	elseif event == "PLAYER_DEAD" then
		-- dying takes your buffs: after the graveyard you are buffed again (battleground mode remembers you otherwise)
		local guid = UnitGUID("player")
		ns.Select.ForgetKey((guid and not issecretvalue(guid)) and guid or "unit:player")
	else
		-- UNIT_SPELLCAST_FAILED / FAILED_QUIET / INTERRUPTED: why a cast died after it started
		if pendingRecent() then WM:Log("evt", event, ns.SafeStr(select(2, ...)), ns.SafeStr(select(3, ...)), ns.SafeStr(select(4, ...))) end
	end
end)

----------------------------------------------------------------------
-- Keybind: the action is declared in Bindings.xml, so the key is chosen in Blizzard's own
-- Key Bindings window (under "WellMet"). These globals must exist when that window builds.
----------------------------------------------------------------------
_G.BINDING_HEADER_WELLMET = "WellMet"
-- "(WellMet)" is in the name on purpose: the Key Bindings search matches words in binding names only, so
-- searching "WellMet" finds exactly this binding (see WM:OpenKeyBindings).
_G["BINDING_NAME_" .. CLICK_ACTION] = "Buff the next nearby player (WellMet)"
ns.CLICK_ACTION = CLICK_ACTION

----------------------------------------------------------------------
-- Init (PLAYER_LOGIN)
----------------------------------------------------------------------
function WM:InitCast()
	for _, e in ipairs({ "UNIT_SPELLCAST_SENT", "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_FAILED",
		"UNIT_SPELLCAST_FAILED_QUIET", "UNIT_SPELLCAST_INTERRUPTED" }) do
		castFrame:RegisterUnitEvent(e, "player")
	end
	castFrame:RegisterEvent("UI_ERROR_MESSAGE")
	castFrame:RegisterEvent("PLAYER_TARGET_CHANGED")
	castFrame:RegisterEvent("PLAYER_DEAD")
end
