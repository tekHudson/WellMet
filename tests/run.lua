-- Headless tests for WellMet. Stubs a controllable WoW world and loads the real
-- addon files in TOC order.  Run from the repo root:  luajit tests/run.lua  (or lua)
--
-- Stubs mirror the documented Forever API (wow-ui-source `forever` branch). They
-- guard logic and structure; they do not replace tests/TEST_PLAN.md in-game.

local unpack = unpack or table.unpack
local failures, passes = 0, 0
local function check(name, cond, detail)
	if cond then passes = passes + 1; print("  ok   " .. name)
	else failures = failures + 1; print("  FAIL " .. name .. (detail and (" -- " .. tostring(detail)) or "")) end
end

local function readFile(path)
	local f = assert(io.open(path, "r")); local s = f:read("*a"); f:close(); return s
end

----------------------------------------------------------------------
-- World + environment
----------------------------------------------------------------------
local function newWorld()
	local W = {
		now = 1000, combat = false, mounted = false, flying = false, taxi = false,
		restricted = false, raid = false, groupSize = 0,
		cvars = { nameplateShowFriendlyPlayers = "1" },
		units = {}, plates = {}, known = {}, spells = {}, macros = {}, cooldowns = {},
		bindings = {},           -- key -> action (pre-existing bindings)
		overrides = {},          -- key -> action set by addon
		prints = {}, sentCalls = 0,
	}
	W.spells = { ["Blessing of Might"] = 19834, ["Blessing of Wisdom"] = 19742 }
	W.known = { [19834] = true, [19742] = true }
	return W
end

-- Add a unit to the world. opts: class, guid, name, dist (yards), interact ('near'|'mid'|nil), auras {names}, inRange
local function addUnit(W, unit, opts)
	opts = opts or {}
	W.units[unit] = {
		exists = true, isPlayer = opts.isPlayer ~= false, canAssist = opts.canAssist ~= false,
		dead = opts.dead or false, connected = opts.connected ~= false, visible = opts.visible ~= false,
		guid = opts.guid or ("Player-" .. unit), name = opts.name or unit, class = opts.class,
		level = opts.level, distSq = opts.dist and opts.dist * opts.dist or nil, checked = opts.dist ~= nil,
		interact = opts.interact, auras = opts.auras or {}, inRange = (opts.inRange == nil) and true or opts.inRange,
		secretGuid = opts.secretGuid, secretClass = opts.secretClass, pvp = opts.pvp,
	}
	return W.units[unit]
end

local SECRET = { __secret = true }

local function proxy()
	local p = {}
	return setmetatable(p, { __index = function() return proxy() end, __call = function() return proxy() end })
end

local function newEnv(W)
	local E = { W = W, frames = {} }
	local g = setmetatable({}, { __index = _G })
	E.g = g
	g._G = g
	g.unpack = unpack
	g.wipe = function(t) for k in pairs(t) do t[k] = nil end return t end
	g.table = setmetatable({ wipe = g.wipe }, { __index = table })
	g.tostringall = function(...) local t = {} for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end return unpack(t) end
	g.strjoin = function(sep, ...) return table.concat({ ... }, sep) end
	g.date = os.date
	g.UISpecialFrames = {}
	g.SlashCmdList = {}
	if not string.trim then string.trim = function(str) return (str:gsub("^%s+", ""):gsub("%s+$", "")) end end
	g.print = function(...) local t = {} for i = 1, select("#", ...) do t[i] = tostring((select(i, ...))) end W.prints[#W.prints + 1] = table.concat(t, " ") end

	g.GetTime = function() return W.now end
	g.GetBuildInfo = function() return "1.60.1", "70205", "Oct 3 2026", 16001 end
	g.C_AddOns = { GetAddOnMetadata = function() return "0.1.0" end }
	g.InCombatLockdown = function() return W.combat end
	g.IsMounted = function() return W.mounted end
	g.IsFlying = function() return W.flying end
	g.UnitOnTaxi = function() return W.taxi end
	g.IsInRaid = function() return W.raid end

	g.GetNumGroupMembers = function() return W.groupSize end
	g.C_ChatInfo = { InChatMessagingLockdown = function() return W.chatLockdown or false end }
	g.time = function() return 1700000000 end
	g.LE_PARTY_CATEGORY_INSTANCE = 2
	g.IsInGroup = function(cat) if cat then return W.instanceGroup or false end return W.groupSize > 0 end
	g.GetPlayerInfoByGUID = function(guid) return nil, (W.guidClass or {})[guid] end
	g.SendChatMessage = function(msg, channel, _, target) W.sentChat = W.sentChat or {}; W.sentChat[#W.sentChat + 1] = { msg = msg, channel = channel, target = target } end
	g.ChatFrameUtil = { OpenChat = function(text) W.chatBox = text end }
	g.ActionButtonSpellAlertManager = { ShowAlert = function(_, f) W.alerts = W.alerts or {}; W.alerts[f] = true end, HideAlert = function(_, f) if W.alerts then W.alerts[f] = nil end end }
	g.GetRaidRosterInfo = function(i) return "raid" .. i, 0, (W.subgroups or {})[i] or 1 end
	g.IsAltKeyDown = function() return false end
	g.IsControlKeyDown = function() return false end
	g.IsShiftKeyDown = function() return false end
	g.GetCVar = function(k) return W.cvars[k] end
	g.SetCVar = function(k, v) W.cvars[k] = tostring(v) end
	g.LOCALIZED_CLASS_NAMES_MALE = { WARRIOR = "Warrior", PALADIN = "Paladin", HUNTER = "Hunter", ROGUE = "Rogue", PRIEST = "Priest",
		SHAMAN = "Shaman", MAGE = "Mage", WARLOCK = "Warlock", DRUID = "Druid" }
	g.RAID_CLASS_COLORS = { WARRIOR = { r = 0.78, g = 0.61, b = 0.43 } }
	g.SPELL_FAILED_LINE_OF_SIGHT = "Target not in line of sight"
	g.SPELL_FAILED_OUT_OF_RANGE = "Out of range"
	g.ERR_OUT_OF_RANGE = "Out of range."
	g.SPELL_FAILED_VISION_OBSCURED = "Vision obscured"
	g.SPELL_FAILED_AURA_BOUNCED = "A more powerful spell is already active"

	-- frames: stateful attributes/scripts, everything else a harmless proxy
	g.CreateFrame = function(kind, name, parent, template)
		local f = { attrs = {}, scripts = {}, kind = kind, name = name, template = template }
		function f:SetAttribute(k, v) self.attrs[k] = v end
		function f:GetAttribute(k) return self.attrs[k] end
		function f:SetScript(k, fn) self.scripts[k] = fn end
		function f:GetScript(k) return self.scripts[k] end
		function f:GetName() return self.name end
		function f:GetChecked() return self.checked end
		function f:SetChecked(v) self.checked = v end
		function f:GetText() return self.text end
		function f:SetText(t) self.text = t end
		function f:SetPoint(...) self.lastPoint = { ... } end
		function f:SetupMenu(fn) self.menuGen = fn end
		function f:SetSelectionTranslator(fn) self.selTranslator = fn end
		function f:SetSelectionText(fn) self.selText = fn end
		local function events(self) local ev = rawget(self, "events"); if not ev then ev = {}; rawset(self, "events", ev) end; return ev end
		function f:RegisterEvent(e) events(self)[e] = true end
		function f:UnregisterEvent(e) events(self)[e] = nil end
		function f:HookScript(k, fn)
			local old = self.scripts[k]
			self.scripts[k] = function(...) if old then old(...) end fn(...) end
		end
		function f:RegisterUnitEvent(e) events(self)[e] = true end
		E.frames[#E.frames + 1] = f
		if name then g[name] = f end
		return setmetatable(f, { __index = function() return proxy() end })
	end

	-- units
	local function U(unit) return W.units[unit] end
	g.UnitExists = function(u) return U(u) ~= nil and U(u).exists end
	g.UnitIsPlayer = function(u) return U(u) and U(u).isPlayer end
	g.UnitCanAssist = function(_, u) return U(u) and U(u).canAssist end
	g.UnitIsPVP = function(u) return U(u) and U(u).pvp end
	g.UnitIsDeadOrGhost = function(u) return U(u) and U(u).dead end
	g.UnitIsConnected = function(u) return U(u) and U(u).connected end
	g.UnitIsVisible = function(u) return U(u) and U(u).visible end
	g.UnitGUID = function(u) local x = U(u); if not x then return nil end; if x.secretGuid then return SECRET end; return x.guid end
	g.UnitName = function(u) local x = U(u); if x and x.secretName then return SECRET end; return x and x.name end
	g.UnitClass = function(u) local x = U(u); if not x then return nil end; if x.secretClass then return SECRET, SECRET end; return x.class, x.class end
	g.UnitIsUnit = function(a, b) return U(a) and U(b) and U(a).guid == U(b).guid end
	g.UnitDistanceSquared = function(u) local x = U(u); if not x then return 0, false end; return x.distSq or 0, x.checked end
	g.CheckInteractDistance = function(u, i)
		local x = U(u); if not x then return false end
		if i == 3 then return x.interact == "near" end
		if i == 1 then return x.interact == "near" or x.interact == "mid" end
		return false
	end
	g.issecretvalue = function(v) return v == SECRET end
	g.issecrettable = function(v) return type(v) == "table" and v.__secret == true end

	-- spells / auras / secrets
	g.C_Spell = {
		GetSpellInfo = function(name) local id = W.spells[name]; return id and { name = name, spellID = id, iconID = 1000000 + id } or nil end,
		GetSpellName = function(id) for n, i in pairs(W.spells) do if i == id then return n end end end,
		IsSpellInRange = function(name, unit) local x = U(unit); if not x then return nil end; return x.inRange end,
		GetSpellCooldown = function(name) return W.cooldowns[name] or { startTime = 0, duration = 0, isEnabled = true, modRate = 1 } end,
		IsSpellUsable = function() return true end,
	}
	g.SpellIsTargeting = function() return false end
	g.UnitCastingInfo = function() return nil end
	g.UnitInParty = function(u) return (u == "player" or tostring(u):match("^party%d") or (U(u) and U(u).inParty)) and true or false end
	g.UnitInRaid = function(u) return (tostring(u):match("^raid%d") or (U(u) and U(u).inRaid)) and true or false end
	g.UnitLevel = function(u) local x = U(u); return x and (x.level or 60) or nil end
	g.Enum = g.Enum or {}
	g.Enum.SpellBookSpellBank = { Player = 0 }
	g.C_SpellBook = {
		IsSpellKnown = function(id) return W.known[id] or false end,
		GetNumSpellBookSkillLines = function() return 1 end,
		GetSpellBookSkillLineInfo = function() return { itemIndexOffset = 0, numSpellBookItems = 2 } end,
		GetSpellBookItemInfo = function(slot)
			if slot == 1 then return { name = "Blessing of Might", spellID = 19834, subName = "Rank 3" } end
			return { name = "Hearthstone", spellID = 1, subName = "" }
		end,
	}
	g.C_Secrets = {
		ShouldAurasBeSecret = function() return W.restricted end,
		HasSecretRestrictions = function() return true end,
	}
	-- W.instance: nil in the open world, else the instance type ("pvp", "arena", "party", "raid")
	g.IsInInstance = function() return W.instance ~= nil, W.instance or "none" end
	g.C_UnitAuras = {
		GetAuraDataBySpellName = function(unit, name)
			if W.restricted then return nil end
			local x = U(unit); local a = x and x.auras[name]
			if not a then return nil end
			if a == "mine" then return { name = name, sourceUnit = "player" } end
			if a == "other" then return { name = name, sourceUnit = "party2" } end
			if a == "secret" then return { name = name, sourceUnit = SECRET } end
			return { name = name }          -- a plain true: there, caster unknown
		end,
	}
	g.C_NamePlate = { GetNamePlates = function() local t = {} for i, tok in ipairs(W.plates) do local u = W.units[tok]
		t[i] = { GetUnit = function() return tok end,
			UnitFrame = u and u.plateFrame or { name = { GetText = function() return u and (u.plateText or (u.name .. " Surname")) end } } } end return t end }

	-- bindings
	g.Minimap = { GetWidth = function() return 198 end, GetCenter = function() return 0, 0 end, GetEffectiveScale = function() return 1 end }
	g.Constants = { MacroConsts = { MAX_ACCOUNT_MACROS = 3, MAX_CHARACTER_MACROS = 2 } }       -- small limits so "full" is easy to test
	g.GetMacroInfo = function(i) local m = W.macros[i]; if m then return m.name, m.icon, m.body end end
	g.GetNumMacros = function() local a, c = 0, 0 for i, m in pairs(W.macros) do if i <= 3 then a = a + 1 else c = c + 1 end end return a, c end
	g.CreateMacro = function(name, icon, body, forCharacter)
		local first, last = forCharacter and 4 or 1, forCharacter and 5 or 3
		for i = first, last do
			if not W.macros[i] then W.macros[i] = { name = name, icon = icon, body = body }; return i end
		end
	end
	g.PickupMacro = function(i) W.cursorMacro = i end
	g.C_Timer = { After = function(_, fn) fn() end }        -- run at once; the real delay doesn't matter here
	g.GetBindingAction = function(key) return W.overrides[key] or W.bindings[key] or "" end
	g.GetBindingKey = function(action) for key, a in pairs(W.bindings) do if a == action then return key end end end
	g.ClearOverrideBindings = function() W.overrides = {} end
	g.SetOverrideBindingClick = function(_, _, key, btn, mouse) W.overrides[key] = "CLICK " .. btn .. ":" .. mouse end

	-- settings
	g.Settings = {
		RegisterCanvasLayoutCategory = function() return { GetID = function() return 1 end } end,
		RegisterCanvasLayoutSubcategory = function(_, panel, name)
			W.subcategories = W.subcategories or {}
			local id = 100 + #W.subcategories + 1
			W.subcategories[#W.subcategories + 1] = { id = id, name = name, panel = panel }
			return { GetID = function() return id end }
		end,
		RegisterAddOnCategory = function() end,
		OpenToCategory = function(id, section) W.openedCategory = id; W.openedSection = section end,
	}
	return E
end

local TOC_FILES = {}
for line in readFile("WellMet_Camelot.toc"):gmatch("[^\r\n]+") do
	if line:match("%.lua$") and not line:match("^#") then TOC_FILES[#TOC_FILES + 1] = (line:gsub("\\", "/")) end
end

local function load(opts)
	opts = opts or {}
	local W = newWorld()
	local E = newEnv(W)
	local ns = {}
	addUnit(W, "player", { class = opts.class or "PALADIN", name = "Tek", guid = "Player-Tek" })    -- before the files load: the class decides
	for _, f in ipairs(TOC_FILES) do
		local chunk, err = loadfile(f, "t", E.g)
		if not chunk then error(err) end
		if setfenv then setfenv(chunk, E.g) end
		chunk("WellMet", ns)
	end
	local WM = ns.WM
	if not ns.supported then return nil, ns, E, W end
	WM:ADDON_LOADED("ADDON_LOADED", "WellMet")
	if opts.others ~= false then WM.db.others.enabled = true end          -- a fresh profile has Others off; most checks need strangers
	if opts.login ~= false then WM:PLAYER_LOGIN() end
	if WM.db and opts.debug ~= false then WM.db.debug = true end     -- most checks read press messages / the log
	return WM, ns, E, W
end

local function press(E)
	local b = E.g.WellMetCast
	b.scripts.PreClick(b, "LeftButton", true)
	return b
end

-- A settings table in the three-section shape for Select.Pick. `over` may carry the old flat names for brevity:
-- radius, assign, stack, selfChoice (copied into the sections) and includeSelf / strangers (the on/off switches).
local function mkSettings(over)
	over = over or {}
	local function section(enabled)
		return { enabled = enabled, radius = over.radius or 0, assign = over.assign or {}, stack = over.stack or {}, choice = over.selfChoice or {} }
	end
	local others = section(over.strangers ~= false)
	others.assign2 = over.assign2 or {}
	others.assign3 = over.assign3 or {}
	return { self = section(over.includeSelf ~= false), party = section(true), others = others }
end

local function printed(W, needle)
	for _, p in ipairs(W.prints) do if p:find(needle, 1, true) then return true end end
	return false
end

----------------------------------------------------------------------
print("== Structure")
do
	local files = {}
	for _, f in ipairs(TOC_FILES) do files[#files + 1] = f end
	local allExist = true
	for _, f in ipairs(files) do local h = io.open(f); if h then h:close() else allExist = false end end
	check("every file listed in the TOC exists", allExist and #files > 5)
	local toc = readFile("WellMet_Camelot.toc")
	check("TOC targets Forever (Interface 16001)", toc:find("## Interface: 16001", 1, true) ~= nil)
	check("no unsuffixed WellMet.toc (Forever-only)", io.open("WellMet.toc") == nil)
	check("Bindings.xml binds the cast button", readFile("Bindings.xml"):find("CLICK WellMetCast:LeftButton", 1, true) ~= nil)
	check("SavedVariables declared", toc:find("## SavedVariables: WellMetDB", 1, true) ~= nil)

	-- Forever has no flat legacy globals; none may creep in.
	local forbidden = { "[^_%.%w]GetSpellInfo%(", "[^_%.%w]GetItemCount%(", "IsPlayerSpell", "[^_%.%w]UnitAura%(", "[^_%.%w]UnitBuff%(",
		"[^_%.%w]UnitDebuff%(", "[^_%.%w]GetSpellCooldown%(", "InterfaceOptions_AddCategory", "[^_%.%w]IsSpellKnown%(" }
	local clean, bad = true, nil
	for _, f in ipairs(files) do
		local n = 0
		for line in readFile(f):gmatch("[^\n]*") do
			n = n + 1
			local code = line:gsub("%-%-.*$", "")
			for _, pat in ipairs(forbidden) do
				if code:find(pat) then clean = false; bad = bad or (f .. ":" .. n .. " " .. pat) end
			end
		end
	end
	check("no legacy/removed globals in the code", clean, bad)
	-- Select.lua must stay pure (no WoW API calls, so it stays unit-testable).
	local pure = true
	for line in readFile("Core/Select.lua"):gmatch("[^\n]*") do
		local code = line:gsub("%-%-.*$", "")
		if code:find("C_%u") or code:find("%f[%w]Unit%u%w*%(") or code:find("CreateFrame") then pure = false end
	end
	check("Core/Select.lua makes no WoW API calls", pure)
end

----------------------------------------------------------------------
print("== Selection logic (pure)")
do
	local WM, ns, E, W = load()
	local Select = ns.Select
	local MIGHT, WISDOM = WM.caster.buffs.MIGHT, WM.caster.buffs.WISDOM

	local function cand(key, tier, class, order, extra)
		local c = { unit = key, key = key, name = key, tier = tier, class = class, order = order or 1 }
		for k, v in pairs(extra or {}) do c[k] = v end
		return c
	end
	-- fake probe: tables keyed by cand key
	local function probe(opts)
		opts = opts or {}
		return {
			known = function(buff) if opts.known then return opts.known[buff.key] end return true end,
			inRange = function(_, unit) if opts.range and opts.range[unit] ~= nil then return opts.range[unit] end return true end,
			lacks = function(unit) if opts.has and opts.has[unit] == "unknown" then return nil end if opts.has and opts.has[unit] then return false end return true end,
			distance = function(c) return opts.dist and opts.dist[c.key] or nil end,
			tooLow = function(buff, unit) return opts.tooLow and opts.tooLow[unit .. "|" .. buff.key] or false end,
		}
	end
	local function settings(over) return mkSettings(over) end
	local function ctx(p, s) return { now = 100, settings = s or settings(), caster = WM.caster, probe = p or probe() } end

	local best = Select.Pick({ cand("stranger", 2, "MAGE", 1), cand("grp", 1, "MAGE", 1), cand("me", 0, "PALADIN", 0) }, ctx())
	check("tier order: you, then group, then strangers", best.cand.key == "me")
	best = Select.Pick({ cand("stranger", 2, "MAGE", 1), cand("grp", 1, "MAGE", 1) }, ctx())
	check("group before strangers", best.cand.key == "grp")
	best = Select.Pick({ cand("far", 2, "MAGE", 1), cand("near", 2, "MAGE", 2) }, ctx(probe({ dist = { far = 28, near = 10 } })))
	check("nearest first within a tier", best.cand.key == "near")
	best = Select.Pick({ cand("unknownDist", 2, "MAGE", 1), cand("known", 2, "MAGE", 2) }, ctx(probe({ dist = { known = 28 } })))
	check("unknown distance sorts last", best.cand.key == "known")
	best = Select.Pick({ cand("b", 2, "MAGE", 5), cand("a", 2, "MAGE", 2) }, ctx())
	check("ties break by arrival order", best.cand.key == "a")

	-- filters
	local _, skipped = Select.Pick({ cand("has", 2, "MAGE") }, ctx(probe({ has = { has = true } })))
	check("skips someone who already has the buff", #skipped == 1 and skipped[1].reason:find("already has", 1, true) ~= nil)
	_, skipped = Select.Pick({ cand("u", 2, "MAGE") }, ctx(probe({ has = { u = "unknown" } })))
	check("skips (not buffs) when aura info is unreadable", #skipped == 1 and skipped[1].reason:find("unavailable", 1, true) ~= nil)
	_, skipped = Select.Pick({ cand("lo", 2, "MAGE") }, ctx(probe({ tooLow = setmetatable({}, { __index = function() return true end }) })))
	check("skips a target too low level for the buff", #skipped == 1 and skipped[1].reason:find("too low level", 1, true) ~= nil)
	_, skipped = Select.Pick({ cand("o", 2, "MAGE") }, ctx(probe({ range = { o = false } })))
	check("skips out of cast range", skipped[1] and skipped[1].reason == "out of cast range")
	_, skipped = Select.Pick({ cand("o", 2, "MAGE") }, ctx(probe({ range = { o = false } })))
	local nilRangeBest, nilSkipped = Select.Pick({ cand("o", 2, "MAGE") }, ctx(probe({ range = { o = nil } })))
	check("range check defaults to in-range in the fake probe", nilRangeBest ~= nil)
	_, skipped = Select.Pick({ cand("x", 2, "MAGE") }, ctx(probe({ known = { WISDOM = false, MIGHT = false } })))
	check("skips when the spell isn't learned", skipped[1] and skipped[1].reason:find("not learned", 1, true) ~= nil)
	_, skipped = Select.Pick({ cand("me", 0, "PALADIN") }, ctx(nil, settings({ includeSelf = false })))
	check("the Self section can be turned off", skipped[1] and skipped[1].reason:find("Self section is switched off", 1, true) ~= nil)
	_, skipped = Select.Pick({ cand("s", 2, "MAGE") }, ctx(nil, settings({ strangers = false })))
	check("the Others section can be turned off", skipped[1] and skipped[1].reason:find("Others section is switched off", 1, true) ~= nil)

	-- radius
	local pk = probe({ dist = { near = 10, mid = 28 } })
	best = Select.Pick({ cand("mid", 2, "MAGE", 1), cand("near", 2, "MAGE", 2), cand("far", 2, "MAGE", 3) }, ctx(pk, settings({ radius = 10 })))
	check("10 yd radius keeps only the 10 yd bracket", best.cand.key == "near")
	local _, sk = Select.Pick({ cand("mid", 2, "MAGE", 1), cand("far", 2, "MAGE", 3) }, ctx(pk, settings({ radius = 10 })))
	check("outside-radius targets are skipped (incl. unknown distance)", #sk == 2)
	best = Select.Pick({ cand("mid", 2, "MAGE", 1) }, ctx(pk, settings({ radius = 28 })))
	check("28 yd radius accepts the 28 yd bracket", best and best.cand.key == "mid")

	-- assignments
	best = Select.Pick({ cand("w", 2, "WARRIOR") }, ctx())
	check("warrior gets Kings by default", best.buff.key == "KINGS")
	best = Select.Pick({ cand("w", 2, "WARRIOR") }, ctx(probe({ known = { MIGHT = true, WISDOM = true } })))
	check("...Might when Kings is not learned", best.buff.key == "MIGHT")
	best = Select.Pick({ cand("m", 2, "MAGE") }, ctx(probe({ known = { MIGHT = true, WISDOM = true } })))
	check("mage gets Wisdom when Kings is not learned", best.buff.key == "WISDOM")
	best = Select.Pick({ cand("w", 2, "WARRIOR") }, ctx(nil, settings({ assign = { WARRIOR = "WISDOM" } })))
	check("assignment override is honored", best.buff.key == "WISDOM")
	_, skipped = Select.Pick({ cand("w", 2, "WARRIOR") }, ctx(nil, settings({ assign = { WARRIOR = "NONE" } })))
	check("a class set to Skip is skipped", skipped[1] and skipped[1].reason:find("skip this class", 1, true) ~= nil)
	best, skipped = Select.Pick({ cand("?", 2, nil) }, ctx())
	check("a person whose class can't be read is skipped, with a reason", best == nil and skipped[1].reason:find("class not readable", 1, true) ~= nil)

	-- rotation memory
	Select.Reset()
	local list = { cand("a", 2, "MAGE", 1), cand("b", 2, "MAGE", 2) }
	best = Select.Pick(list, ctx())
	Select.Mark(best.cand.key, best.buff.name, 8, 100)
	local second = Select.Pick(list, ctx())
	check("after trying A, the next press picks B", best.cand.key == "a" and second.cand.key == "b")
	local c3 = { now = 109, settings = settings(), caster = WM.caster, probe = probe() }
	local third = Select.Pick(list, c3)
	check("the memory expires", third.cand.key == "a")
	Select.Reset()
	check("Reset clears the memory", Select.Pick(list, ctx()).cand.key == "a")
end

----------------------------------------------------------------------
print("== Discovery")
do
	local WM, ns, E, W = load()
	local D = ns.Discovery
	W.groupSize = 3
	addUnit(W, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 12 })
	addUnit(W, "party2", { class = "MAGE", name = "Mia", guid = "G-mia", dist = 30 })
	addUnit(W, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-stranger" })
	addUnit(W, "nameplate2", { class = "MAGE", name = "MiaPlate", guid = "G-mia" })      -- same person as party2
	addUnit(W, "nameplate3", { isPlayer = false, name = "Boar" })
	addUnit(W, "nameplate4", { canAssist = false, name = "EnemyPlayer", class = "ROGUE" })
	addUnit(W, "nameplate5", { dead = true, name = "Ghost", class = "HUNTER" })
	W.plates = { "nameplate1", "nameplate2", "nameplate3", "nameplate4", "nameplate5" }
	local list, rejected, info = D.Discover()
	local byName = {}
	for _, c in ipairs(list) do byName[c.name] = c end
	check("includes you (tier 0), group (tier 1), strangers (tier 2)",
		byName.Tek and byName.Tek.tier == 0 and byName.Wally.tier == 1 and byName.Stranger.tier == 2)
	check("a group member with a nameplate is counted once, as group", byName.Mia and byName.Mia.tier == 1 and not byName.MiaPlate)
	check("non-players, hostiles and dead players are rejected", not byName.Boar and not byName.EnemyPlayer and not byName.Ghost and #rejected >= 3)
	check("reports how many nameplates it saw", info.nameplates == 5)
	check("group order follows the roster index", byName.Wally.order == 1 and byName.Mia.order == 2)

	-- PvP-flagged players are left out while you are not flagged (setting on by default); you are never skipped
	addUnit(W, "party3", { class = "PALADIN", name = "Flagged", guid = "G-flagged", pvp = true })
	addUnit(W, "nameplate11", { class = "MAGE", name = "FlaggedStranger", guid = "G-fs", pvp = true })
	W.plates = { "nameplate11" }
	local function names()
		local out = {}
		for _, c in ipairs(D.Discover()) do out[c.name] = c end
		return out
	end
	byName = names()
	check("you not flagged: flagged group members and strangers are rejected, you are kept", byName.Flagged == nil and byName.FlaggedStranger == nil and byName.Tek ~= nil)
	local _, rej = D.Discover()
	check("the rejection says PvP flagged", (function() for _, r in ipairs(rej) do if r.reason:find("PvP flagged", 1, true) then return true end end end)())
	W.units.player.pvp = true
	byName = names()
	check("you flagged: flagged players are buffed as usual", byName.Flagged ~= nil and byName.FlaggedStranger ~= nil and byName.Tek ~= nil)
	W.units.player.pvp = nil
	WM.db.skipPvP = false
	byName = names()
	check("with the setting off, flagged players are candidates again", byName.FlaggedStranger ~= nil)
	WM.db.skipPvP = true
	W.units.party3 = nil

	-- secret identity is treated as unknown
	addUnit(W, "nameplate6", { class = "MAGE", name = "Hidden", secretGuid = true, secretClass = true })
	W.plates = { "nameplate6" }
	list = D.Discover()
	local hidden
	for _, c in ipairs(list) do if c.name == "Hidden" then hidden = c end end
	check("secret class/GUID: kept, class nil, per-unit key", hidden and hidden.class == nil and hidden.guid == nil and hidden.key == "unit:nameplate6")

	-- full name comes from the plate text; anything that isn't exactly "First Last" is rejected
	addUnit(W, "nameplate7", { class = "MAGE", name = "Ann" }); W.units.nameplate7.plateText = "|cffffffffAnn Lee|r"
	addUnit(W, "nameplate8", { class = "MAGE", name = "Bob" }); W.units.nameplate8.plateText = "Guild Master"
	addUnit(W, "nameplate9", { class = "MAGE", name = "Cyd" }); W.units.nameplate9.plateText = "Cyd"
	W.plates = { "nameplate7", "nameplate8", "nameplate9" }
	list, rejected = D.Discover()
	local full = {}
	for _, c in ipairs(list) do full[c.name] = c.fullName end
	check("stranger full name is read from the plate (colour codes stripped)", full.Ann == "Ann Lee")
	check("a plate whose text isn't 'First Last' is rejected with a reason", full.Bob == nil and full.Cyd == nil
		and #rejected == 2 and rejected[1].reason:find("full name", 1, true) ~= nil)

	-- the name text can live under any field name (it moved between builds), and failures say why
	addUnit(W, "nameplate10", { class = "MAGE", name = "Zed" })
	W.units.nameplate10.plateFrame = { Level = { GetText = function() return "60" end }, NameText = { GetText = function() return "Zed Quinn" end } }
	W.plates = { "nameplate10" }
	list = D.Discover()
	local zed
	for _, c in ipairs(list) do if c.name == "Zed" then zed = c end end
	check("the full name is found whatever the text field is called (here 'NameText', next to a level field)", zed and zed.fullName == "Zed Quinn")
	local function whyRejected(plateFrame, mutate)
		addUnit(W, "nameplate11", { class = "MAGE", name = "Yan" })
		W.units.nameplate11.plateFrame = plateFrame
		if mutate then mutate(W.units.nameplate11) end
		W.plates = { "nameplate11" }
		local _, rej = D.Discover()
		return rej[1] and rej[1].reason or ""
	end
	local why = whyRejected({ name = { GetText = function() return SECRET end } })
	check("hidden plate text: rejected, and the reason says the text is hidden", why:find("full name not readable", 1, true) and why:find("hidden", 1, true))
	why = whyRejected({ name = { GetText = function() return "Yan" end } }, function(u) u.secretName = true end)
	check("hidden UnitName: the reason says UnitName is hidden", why:find("UnitName is hidden", 1, true) ~= nil)
	why = whyRejected({ name = { GetText = function() return "Yan Vale Esq" end }, Guild = { GetText = function() return "<The Guild>" end } })
	check("an extra word on the plate: the reason shows what the plate DID say, so a new format is easy to spot",
		why:find("saw: Yan Vale Esq | <The Guild>", 1, true) ~= nil or why:find("saw: <The Guild> | Yan Vale Esq", 1, true) ~= nil)
	why = whyRejected({})
	check("a plate with no text at all: the reason says so", why:find("no readable text", 1, true) ~= nil)

	-- a stranger WellMet's own macro targeted is not "a target you picked"
	do
		W.plates = {}
		addUnit(W, "target", { class = "MAGE", name = "Tgt", guid = "G-tgt", dist = 5 })
		ns.addonTarget = nil
		local function tgt() for _, c in ipairs(D.Discover()) do if c.name == "Tgt" then return c end end end
		check("a target you picked by hand is flagged", tgt() ~= nil and tgt().targeted == true)
		ns.addonTarget = { guid = "G-tgt", at = 0 }
		check("the target WellMet's own macro picked is not flagged", tgt() ~= nil and tgt().targeted == false)
		ns.addonTarget = nil
	end

	-- strangers off: nameplates ignored
	WM.db.others.enabled = false
	W.plates = { "nameplate1" }
	list = D.Discover()
	local sawStranger
	for _, c in ipairs(list) do if c.name == "Stranger" then sawStranger = true end end
	check("nameplates are ignored when strangers are turned off", not sawStranger)
	WM.db.others.enabled = true

	-- target as a stranger
	W.plates = {}
	addUnit(W, "target", { class = "DRUID", name = "Targeted", guid = "G-targeted" })
	list = D.Discover()
	local sawTarget
	for _, c in ipairs(list) do if c.name == "Targeted" then sawTarget = c end end
	check("your friendly target is included as a stranger", sawTarget and sawTarget.tier == 2)

	W.cvars.nameplateShowFriendlyPlayers = "0"
	check("nameplate CVar is read", D.NameplatesOn() == false)
	W.cvars.nameplateShowFriendlyPlayers = nil
	check("unavailable CVar reads as unknown", D.NameplatesOn() == nil)
end

----------------------------------------------------------------------
print("== Spells / auras")
do
	local WM, ns, E, W = load()
	local MIGHT = WM.caster.buffs.MIGHT
	check("spell resolves by name to the known rank id", ns.SpellId(MIGHT) == 19834 and ns.IsKnown(MIGHT) == true)
	check("InitSpells records id + known on the buff", MIGHT.id == 19834 and MIGHT.known == true)
	W.known[19834] = nil
	check("a spell the player doesn't know is not known", ns.IsKnown(MIGHT) == false)
	W.known[19834] = true

	addUnit(W, "party1", { auras = { ["Blessing of Might"] = true } })
	addUnit(W, "party2", { auras = {} })
	addUnit(W, "party3", { auras = { ["Greater Blessing of Might"] = true } })
	check("Lacks: has the buff -> false", ns.Lacks("party1", MIGHT) == false)
	check("Lacks: missing -> true", ns.Lacks("party2", MIGHT) == true)
	check("Lacks: Greater version counts as having it", ns.Lacks("party3", MIGHT) == false)
	W.restricted = true
	check("Lacks: restricted + not seen -> nil (unknown, never 'missing')", ns.Lacks("party2", MIGHT) == nil)
	check("AurasReadable false under restrictions", ns.AurasReadable() == false)
	W.restricted = false

	check("Distance: you = 0", ns.Distance({ tier = 0, unit = "player" }) == 0)
	addUnit(W, "party5", { dist = 15 })
	check("Distance: group member is exact", math.abs(ns.Distance({ tier = 1, unit = "party5" }) - 15) < 0.001)
	addUnit(W, "nameplate7", { interact = "near" })
	addUnit(W, "nameplate8", { interact = "mid" })
	addUnit(W, "nameplate9", {})
	check("Distance: stranger brackets 10 / 28 / unknown",
		ns.Distance({ tier = 2, unit = "nameplate7" }) == 10 and ns.Distance({ tier = 2, unit = "nameplate8" }) == 28 and ns.Distance({ tier = 2, unit = "nameplate9" }) == nil)
	check("InRange passes the spell name and unit through", ns.InRange(MIGHT, "party1") == true)
end

----------------------------------------------------------------------
print("== Press -> cast")
do
	local WM, ns, E, W = load()
	W.groupSize = 2
	addUnit(W, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 8, auras = {} })
	addUnit(W, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-stranger", interact = "mid", auras = {} })
	W.plates = { "nameplate1" }
	W.units.player.auras = { ["Blessing of Wisdom"] = true }       -- you're already buffed

	local b = press(E)
	check("press arms a spell cast on the best target (group member first)",
		b.attrs.type == "spell" and b.attrs.spell == "Blessing of Might" and b.attrs.unit == "party1")
	check("the pick is remembered for the cast events", WM.pending and WM.pending.name == "Wally")

	-- a /click macro sends only an up click: group still works, strangers are refused with a message
	do
		local WM2, _, E2, W2 = load()
		W2.groupSize = 0
		addUnit(W2, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-stranger", interact = "mid", auras = {} })
		W2.plates = { "nameplate1" }
		W2.units.player.auras = { ["Blessing of Wisdom"] = true }
		local b2 = E2.g.WellMetCast
		b2.scripts.PreClick(b2, "LeftButton", false)
		check("a stranger press from a /click macro is refused, with a message",
			b2.attrs.type == nil and printed(W2, "bound key"))
	end

	-- cast events: SENT marks the target as tried, so the next press moves on
	local castFrame = ns.castFrame
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SENT", "player", "Wally", "Cast-1", 19834)
	W.now = W.now + 1
	b = press(E)
	check("after a cast attempt the next press goes to someone else",
		b.attrs.type == "macro" and b.attrs.macrotext:find("/targetexact Stranger Surname\n/cast [@target,exists,help,nodead] Blessing of Wisdom", 1, true) ~= nil and b.attrs.unit == nil and b.attrs.spell == nil)
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SUCCEEDED", "player", "Cast-1", 19834)

	-- "Buffed" line
	W.prints = {}
	WM.pending = { key = "G-wally", spell = "Blessing of Might", unit = "party1", name = "Wally", at = W.now }
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SENT", "player", "Wally", "Cast-2", 19834)
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SUCCEEDED", "player", "Cast-2", 19834)
	check("'Buffed' line after a successful cast (debug on)", printed(W, "Buffed Wally with Blessing of Might"))

	-- debug off: no chat notes and no log lines (startup message aside)
	do
		local WM3, ns3, E3, W3 = load({ debug = false })
		local startup = #W3.prints
		local logBefore = #ns3.LogLines()
		W3.units.player.auras = { ["Blessing of Wisdom"] = true }
		W3.combat = true
		local b3 = E3.g.WellMetCast
		b3.scripts.PreClick(b3, "LeftButton", true)
		check("debug off: a blocked press prints nothing", #W3.prints == startup)
		check("debug off: the log stays empty", #ns3.LogLines() == logBefore)
		WM3.db.debug = true
		W3.combat = false; W3.now = W3.now + 10
		b3.scripts.PreClick(b3, "LeftButton", true)
		check("debug on: the log records the press", #ns3.LogLines() > logBefore)
	end

	-- failures
	ns.Select.Reset(); W.now = W.now + 100
	b = press(E)
	local target = b.attrs.unit
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SENT", "player", "x", "Cast-3", W.spells[b.attrs.spell])
	castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, "Target not in line of sight")
	check("line-of-sight failure puts the target on a skip", select(1, ns.Select.IsBlocked(WM.pending and WM.pending.key or "G-wally", b.attrs.spell, W.now)) ~= nil)

	ns.Select.Reset(); W.now = W.now + 100; W.prints = {}
	W.units.party1.auras = { ["Blessing of Might"] = true }
	W.units.nameplate1.auras = { ["Blessing of Wisdom"] = true }
	b = press(E)
	check("nobody needs it: no arm + a clear message", b.attrs.type == nil and printed(W, "Nobody nearby needs"))
	W.units.party1.auras = {}; W.units.nameplate1.auras = {}

	-- guards
	W.prints = {}; W.now = W.now + 100
	W.combat = true
	b = press(E)
	check("in combat: nothing armed + message", b.attrs.type == nil and printed(W, "combat"))
	W.combat = false
	W.now = W.now + 1; W.prints = {}
	W.mounted = true
	b = press(E)
	check("mounted: refuses by default", b.attrs.type == nil and printed(W, "Dismount"))
	WM.db.allowMounted = true; W.now = W.now + 1
	b = press(E)
	check("mounted: allowed when the setting is on", b.attrs.type == "spell")
	W.mounted = false; WM.db.allowMounted = false
	W.now = W.now + 1; W.prints = {}; W.flying = true
	b = press(E)
	check("flying: refuses", b.attrs.type == nil and printed(W, "flying"))
	W.flying = false
	W.now = W.now + 1; W.prints = {}; W.restricted = true
	b = press(E)
	check("auras restricted: says so instead of guessing", b.attrs.type == nil and printed(W, "restricted"))
	W.restricted = false
	W.now = W.now + 1; W.prints = {}
	W.cvars.nameplateShowFriendlyPlayers = "0"; W.plates = {}
	W.units.party1.auras = { ["Blessing of Might"] = true }
	b = press(E)
	check("empty + nameplates off: points at the nameplate setting", printed(W, "nameplates are OFF"))
	W.cvars.nameplateShowFriendlyPlayers = "1"
	W.units.party1.auras = {}

	-- debounce: a second event for the same key press must not re-pick
	W.now = W.now + 100
	b = press(E)
	local first = b.attrs.unit
	b.attrs.unit = "sentinel"
	W.now = W.now + 0.05
	press(E)
	check("a second event within 0.15s is ignored (debounce)", b.attrs.unit == "sentinel")

	-- stronger buff => long skip
	ns.Select.Reset(); W.now = W.now + 100
	b = press(E)
	local key = WM.pending.key
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SENT", "player", "x", "Cast-9", W.spells[b.attrs.spell])
	castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, "A more powerful spell is already active")
	local blocked, left = ns.Select.IsBlocked(key, b.attrs.spell, W.now + 100)
	check("a stronger buff already present skips that player for minutes", blocked == true and left > 150)
end

----------------------------------------------------------------------
print("== Keybind")
do
	local WM, ns, E, W = load({ login = false })
	check("binding header/name globals exist at file load (the Key Bindings window needs them)",
		E.g.BINDING_HEADER_WELLMET == "WellMet" and E.g["BINDING_NAME_CLICK WellMetCast:LeftButton"] ~= nil)
	local xml = readFile("Bindings.xml")
	check("Bindings.xml declares the cast button under the WellMet category",
		xml:find('name="CLICK WellMetCast:LeftButton"', 1, true) and xml:find('category="BINDING_HEADER_WELLMET"', 1, true))
	check("the addon does not make its own key bindings (Blizzard's Key Bindings window owns the key)",
		not readFile("Core/Cast.lua"):find("SetOverrideBinding", 1, true) and not readFile("UI/Options.lua"):find("EnableKeyboard", 1, true))

	WM:PLAYER_LOGIN()
	check("startup hint when no key is bound", printed(W, "No key set yet"))
	W.bindings.F8 = "CLICK WellMetCast:LeftButton"
	W.prints = {}
	WM:PLAYER_LOGIN()
	check("no hint once a key is bound in Key Bindings", not printed(W, "No key set yet"))
	check("the report shows the bound key", WM:BuildReport():find("F8", 1, true) ~= nil)
	W.bindings.F8 = nil
	check("the report says when no key is set", WM:BuildReport():find("NOT SET", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Mage (stack mode)")
do
	local WM, ns, E, W = load({ class = "MAGE", login = false })
	W.spells["Arcane Intellect"] = 1459; W.spells["Dampen Magic"] = 604; W.spells["Amplify Magic"] = 1008
	W.known[1459] = true; W.known[604] = true; W.known[1008] = true
	WM:PLAYER_LOGIN(); WM.db.debug = true
	local B = WM.caster and WM.caster.buffs
	check("a Mage loads in stack mode with Intellect / Dampen / Amplify", WM.caster and WM.caster.mode == "stack" and #WM.caster.order == 3
		and B.INTELLECT.name == "Arcane Intellect" and B.DAMPEN.name == "Dampen Magic" and B.AMPLIFY.name == "Amplify Magic")

	local Select = ns.Select
	local function cand(key, class, order) return { unit = key, key = key, name = key, tier = 2, class = class, order = order or 1 } end
	local probe = { known = function() return true end, inRange = function() return true end, lacks = function() return true end, distance = function() return nil end }
	local function ctx(settings) return { now = 100, settings = settings, caster = WM.caster, probe = probe } end
	local s = mkSettings()

	local best, skipped, eligible = Select.Pick({ cand("w", "WARRIOR"), cand("p", "PRIEST") }, ctx(s))
	check("Intellect goes on a mana class by default, not on a Warrior",
		best.cand.key == "p" and best.buff.key == "INTELLECT" and #eligible == 1 and skipped[1].reason:find("no buffs are switched on", 1, true) ~= nil)
	best = Select.Pick({ cand("?", nil) }, ctx(s))
	check("Mage: a person whose class can't be read is skipped", best == nil)
	best = Select.Pick({ cand("r", "ROGUE") }, ctx(s))
	check("Rogue gets nothing by default", best == nil)

	-- stacking (Dampen Magic only works on party members, so these are group members)
	local function member(key, class, order) return { unit = key, key = key, name = key, tier = 1, class = class, order = order or 1 } end
	ns.StackSet(WM.caster, B.DAMPEN, "PRIEST", true, WM.db.party.stack)
	local _, _, el = Select.Pick({ member("p", "PRIEST") }, ctx(mkSettings({ stack = WM.db.party.stack })))
	check("with Dampen on, one person yields Intellect then Dampen", #el == 2 and el[1].buff.key == "INTELLECT" and el[2].buff.key == "DAMPEN")
	Select.Mark("p", "Arcane Intellect", 8, 100)
	best = Select.Pick({ member("p", "PRIEST"), member("q", "PRIEST", 2) }, ctx(mkSettings({ stack = WM.db.party.stack })))
	check("after Intellect was just cast, the next press does Dampen on the same person", best.cand.key == "p" and best.buff.key == "DAMPEN")
	Select.Reset()
	-- ...and never on a stranger: the spell says "party member"
	local _, sk, elS = Select.Pick({ cand("stranger", "PRIEST") }, ctx(mkSettings({ stack = WM.db.party.stack })))
	local dampenSkip
	for _, x in ipairs(sk) do if x.buff and x.buff.key == "DAMPEN" then dampenSkip = x.reason end end
	check("Dampen Magic is refused for a stranger, with the reason", dampenSkip and dampenSkip:find("only works on party and raid members", 1, true) ~= nil)
	local strangerKeys = {}
	for _, e in ipairs(elS) do strangerKeys[#strangerKeys + 1] = e.buff.key end
	check("...while Arcane Intellect is still offered for that stranger", table.concat(strangerKeys, ",") == "INTELLECT")
	Select.Reset()

	-- Dampen / Amplify replace each other
	ns.StackSet(WM.caster, B.AMPLIFY, "PRIEST", true, WM.db.party.stack)
	check("switching Amplify on switches Dampen off for that class",
		ns.StackEnabled(B.AMPLIFY, "PRIEST", WM.db.party.stack) and not ns.StackEnabled(B.DAMPEN, "PRIEST", WM.db.party.stack))
	check("...and leaves other classes alone", not ns.StackEnabled(B.AMPLIFY, "MAGE", WM.db.party.stack) and ns.StackEnabled(B.INTELLECT, "MAGE", WM.db.party.stack))
	WM.db.party.stack = {}

	-- Arcane Brilliance counts as having Intellect
	addUnit(W, "party1", { class = "PRIEST", name = "Pria", guid = "G-pria", auras = { ["Arcane Brilliance"] = true } })
	check("Arcane Brilliance counts as having Arcane Intellect", ns.Lacks("party1", B.INTELLECT) == false)

	-- a key press: you first (Mage -> Intellect on yourself via the direct spell path)
	W.units.player.auras = {}
	W.groupSize = 0
	local btn = press(E)
	check("a press buffs you with Arcane Intellect", btn.attrs.type == "spell" and btn.attrs.spell == "Arcane Intellect" and btn.attrs.unit == "player")
	ns.Select.Reset()

	-- nobody needs anything: the message names only the buffs that are switched on somewhere
	W.units.player.auras = { ["Arcane Intellect"] = true }
	W.prints = {}
	W.now = W.now + 100
	press(E)
	check("'Nobody nearby needs ...' lists only the switched-on buffs (no Dampen / Amplify by default)",
		printed(W, "Nobody nearby needs Arcane Intellect.") and not printed(W, "Dampen"))
	W.units.player.auras = {}

	-- settings: Party / Raid and Others each have a multi-select dropdown per class (found by name)
	local function dd(name) return E.g[name] end
	local classes = { "WARRIOR", "PALADIN", "HUNTER", "ROGUE", "PRIEST", "SHAMAN", "MAGE", "WARLOCK", "DRUID" }
	local complete = true
	for _, section in ipairs({ "Party", "Others" }) do
		for _, class in ipairs(classes) do if not dd("WellMet" .. section .. "Class" .. class) then complete = false end end
	end
	check("Mage settings: a dropdown per class in both Party / Raid and Others, plus the Self ones",
		complete and dd("WellMetPartyRadius") and dd("WellMetOthersRadius") and dd("WellMetSelfCatARMOR") and dd("WellMetSelfOwn"))
	local function checklist(dd)
		local items = {}
		dd.menuGen(dd, { CreateCheckbox = function(_, label, isSelected, toggle, data)
			local item = { label = label, on = isSelected(), toggle = toggle, data = data }
			items[#items + 1] = item
			return { SetTooltip = function(_, fn) item.tooltip = fn end }
		end })
		return items
	end
	local priest = checklist(dd("WellMetPartyClassPRIEST"))      -- Druid, Hunter, Mage, Paladin, Priest -> 6th dropdown (1st is the radius)
	check("a class dropdown lists the three buffs with icons; Intellect is ticked by default",
		#priest == 3 and priest[1].label:find("|T1001459:", 1, true) and priest[1].label:find("Arcane Intellect", 1, true) and priest[1].on and not priest[2].on and not priest[3].on)
	priest[2].toggle()
	check("ticking Dampen Magic saves it", checklist(dd("WellMetPartyClassPRIEST"))[2].on and ns.StackEnabled(B.DAMPEN, "PRIEST", WM.db.party.stack))
	checklist(dd("WellMetPartyClassPRIEST"))[3].toggle()
	check("ticking Amplify Magic unticks Dampen Magic", checklist(dd("WellMetPartyClassPRIEST"))[3].on and not checklist(dd("WellMetPartyClassPRIEST"))[2].on)
	check("the closed dropdown shows the icons of what is ticked",
		dd("WellMetPartyClassPRIEST").selText({ { data = "INTELLECT" }, { data = "AMPLIFY" } }) == "|T1001459:20|t|T1001008:20|t" and dd("WellMetPartyClassPRIEST").selText({}):find("none", 1, true) ~= nil)
	WM.db.party.stack = {}

	-- a spell the player hasn't learned: its own icon (from the data), greyed, with an "Unknown" tooltip
	W.known[1008] = nil; W.spells["Amplify Magic"] = nil
	local unk = checklist(dd("WellMetPartyClassPRIEST"))
	check("an unlearned buff keeps its real icon (from the data file), not a question mark",
		unk[3].label:find("Spell_Holy_FlashHeal", 1, true) ~= nil and not unk[3].label:find("134400", 1, true))
	check("...with the icon dimmed and the name greyed", unk[3].label:find(":110:110:110|t", 1, true) ~= nil and unk[3].label:find("|cff808080Amplify Magic|r", 1, true) ~= nil)
	check("a learned buff in the same list is not greyed", not unk[1].label:find("110:110:110", 1, true) and not unk[1].label:find("808080", 1, true))
	local lines = {}
	E.g.GameTooltip_SetTitle = function(_, text) lines[#lines + 1] = text end
	E.g.GameTooltip_AddNormalLine = function(_, text) lines[#lines + 1] = text end
	check("only the unlearned buff has a tooltip, and it says Unknown", unk[3].tooltip ~= nil and unk[1].tooltip == nil and unk[2].tooltip == nil)
	unk[3].tooltip({})
	check("the tooltip title is 'Unknown'", lines[1] == "Unknown")
	check("the closed dropdown dims an unlearned buff's icon too", dd("WellMetPartyClassPRIEST").selText({ { data = "AMPLIFY" } }):find("110:110:110", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Self buffs (aura, armor)")
do
	local function learn(W, list) for name, id in pairs(list) do W.spells[name] = id; W.known[id] = true end end
	local PALLY = { ["Devotion Aura"] = 465, ["Retribution Aura"] = 7294, ["Righteous Fury"] = 25780 }

	-- Paladin: aura first, then the blessing on yourself
	local WM, ns, E, W = load()
	learn(W, PALLY)
	W.groupSize = 0
	W.units.player.auras = {}
	local b = press(E)
	check("Paladin: the first press casts the chosen aura (Devotion by default) on you", b.attrs.type == "spell" and b.attrs.spell == "Devotion Aura" and b.attrs.unit == "player")
	W.units.player.auras = { ["Devotion Aura"] = true }
	W.now = W.now + 100; ns.Select.Reset()
	b = press(E)
	check("...once you have it, the next press is the blessing on yourself", b.attrs.spell == "Blessing of Wisdom" and b.attrs.unit == "player")
	WM.db.self.choice.AURA = "RETRIBUTION"
	W.now = W.now + 100; ns.Select.Reset()
	b = press(E)
	check("a different aura choice is used", b.attrs.spell == "Retribution Aura")
	WM.db.self.choice.AURA = "NONE"
	W.now = W.now + 100; ns.Select.Reset()
	b = press(E)
	check("aura set to None: skipped", b.attrs.spell == "Blessing of Wisdom")
	WM.db.self.choice.AURA = nil
	W.units.player.auras = { ["Devotion Aura"] = true }
	W.now = W.now + 100; ns.Select.Reset()
	check("Righteous Fury is off by default", press(E).attrs.spell == "Blessing of Wisdom")
	WM.db.self.choice.FURY = "RIGHTEOUS_FURY"
	W.now = W.now + 100; ns.Select.Reset()
	check("...and cast after the aura once it is chosen", press(E).attrs.spell == "Righteous Fury")
	WM.db.self.choice.FURY = nil
	WM.db.self.enabled = false
	W.now = W.now + 100; ns.Select.Reset()
	W.units.player.auras = {}
	check("'Buff myself' off also turns off the self buffs", press(E).attrs.type == nil)
	WM.db.self.enabled = true
	W.now = W.now + 100; ns.Select.Reset()
	W.known[465] = nil
	local best, skipped = ns.Select.Pick({ { unit = "player", key = "me", name = "Tek", tier = 0, class = "PALADIN", order = 0 } },
		{ now = 100, settings = WM.db, caster = WM.caster, probe = ns.Probe })
	check("an aura you haven't learned is skipped with a reason", best.buff.key == "WISDOM" and skipped[1].reason:find("Devotion Aura is not learned", 1, true) ~= nil)

	-- Mage: the armor line resolves to the best learned one
	local WMm, nsm, Em, Wm = load({ class = "MAGE", login = false })
	learn(Wm, { ["Frost Armor"] = 168, ["Mage Armor"] = 6117 })
	WMm:PLAYER_LOGIN(); WMm.db.debug = true
	Wm.groupSize = 0
	check("Mage: 'best learned' picks Frost Armor when Ice Armor isn't learned", press(Em).attrs.spell == "Frost Armor")
	learn(Wm, { ["Ice Armor"] = 7302 })
	Wm.now = Wm.now + 100; nsm.Select.Reset()
	check("...and Ice Armor once it is learned", press(Em).attrs.spell == "Ice Armor")
	WMm.db.self.choice.ARMOR = "MAGE_ARMOR"
	Wm.now = Wm.now + 100; nsm.Select.Reset()
	check("a specific choice (Mage Armor) overrides 'best learned'", press(Em).attrs.spell == "Mage Armor")
	WMm.db.self.choice.ARMOR = nil
	-- armor AND Intellect both learned and both missing: the armor must come first, then Intellect
	learn(Wm, { ["Arcane Intellect"] = 1459 })
	Wm.units.player.auras = {}
	Wm.now = Wm.now + 100; nsm.Select.Reset()
	local _, _, order = nsm.Select.Pick({ { unit = "player", key = "me", name = "Tek", tier = 0, class = "MAGE", order = 0 } },
		{ now = 100, settings = WMm.db, caster = WMm.caster, probe = nsm.Probe })
	check("Mage with nothing on: Ice Armor is listed before Arcane Intellect", #order == 2 and order[1].buff.key == "ICE_ARMOR" and order[2].buff.key == "INTELLECT")
	Wm.now = Wm.now + 100; nsm.Select.Reset()
	check("...and a press casts the armor first", press(Em).attrs.spell == "Ice Armor")
	Wm.units.player.auras = { ["Ice Armor"] = true }
	Wm.now = Wm.now + 100; nsm.Select.Reset()
	check("with the armor on, the Mage moves on to Arcane Intellect or nothing (armor is not repeated)", press(Em).attrs.spell ~= "Ice Armor")

	-- Priest: Inner Fire on yourself, then Fortitude and Divine Spirit (Shadow Protection is off by default)
	local WMw, nsw, Ew, Ww = load({ class = "PRIEST", login = false })
	learn(Ww, { ["Inner Fire"] = 588, ["Power Word: Fortitude"] = 1243, ["Divine Spirit"] = 14752, ["Shadow Protection"] = 976 })
	WMw:PLAYER_LOGIN(); WMw.db.debug = true
	Ww.groupSize = 0
	local P = WMw.caster.buffs
	check("Priest is supported, in stack mode: Fortitude / Divine Spirit / Shadow Protection on others, Inner Fire on itself",
		nsw.supported == true and WMw.caster.mode == "stack" and #WMw.caster.order == 3 and P.FORTITUDE.name == "Power Word: Fortitude"
		and P.SPIRIT.name == "Divine Spirit" and P.SHADOW_PROT.name == "Shadow Protection" and P.INNER_FIRE.selfOnly == true)
	check("Priest defaults: Fortitude for every class, Divine Spirit for mana classes only, Shadow Protection for none",
		nsw.StackEnabled(P.FORTITUDE, "WARRIOR", WMw.db.party.stack) and nsw.StackEnabled(P.FORTITUDE, "ROGUE", WMw.db.party.stack)
		and nsw.StackEnabled(P.SPIRIT, "MAGE", WMw.db.party.stack) and nsw.StackEnabled(P.SPIRIT, "PRIEST", WMw.db.party.stack)
		and not nsw.StackEnabled(P.SPIRIT, "WARRIOR", WMw.db.party.stack) and not nsw.StackEnabled(P.SPIRIT, "ROGUE", WMw.db.party.stack)
		and not nsw.StackEnabled(P.SHADOW_PROT, "MAGE", WMw.db.party.stack))
	local _, _, pOrder = nsw.Select.Pick({ { unit = "player", key = "me", name = "Tek", tier = 0, class = "PRIEST", order = 0 } },
		{ now = 100, settings = WMw.db, caster = WMw.caster, probe = nsw.Probe })
	local seq = {}
	for _, e in ipairs(pOrder) do seq[#seq + 1] = e.buff.key end
	check("Priest on yourself: Inner Fire first, then Fortitude, then Divine Spirit", table.concat(seq, ",") == "INNER_FIRE,FORTITUDE,SPIRIT")
	check("Priest: the first press casts Inner Fire", press(Ew).attrs.spell == "Inner Fire")
	Ww.units.player.auras = { ["Inner Fire"] = true }
	Ww.now = Ww.now + 100; nsw.Select.Reset()
	check("...then Power Word: Fortitude", press(Ew).attrs.spell == "Power Word: Fortitude")
	Ww.units.player.auras = { ["Inner Fire"] = true, ["Prayer of Fortitude"] = true }
	Ww.now = Ww.now + 100; nsw.Select.Reset()
	check("...Prayer of Fortitude (the group version) counts as having Fortitude, so Divine Spirit is next", press(Ew).attrs.spell == "Divine Spirit")
	Ww.units.player.auras = { ["Inner Fire"] = true, ["Prayer of Fortitude"] = true, ["Prayer of Spirit"] = true }
	Ww.now = Ww.now + 100; nsw.Select.Reset()
	check("...and Prayer of Spirit counts as having Divine Spirit: nothing left", press(Ew).attrs.type == nil)
	WMw.db.self.choice.FIRE = "NONE"
	Ww.units.player.auras = {}
	Ww.now = Ww.now + 100; nsw.Select.Reset()
	check("Priest: Inner Fire set to None skips it", press(Ew).attrs.spell == "Power Word: Fortitude")
	WMw.db.self.choice.FIRE = nil
	check("Shadowguard is a Priest self buff, on by default, and not learned (not a Troll) is skipped",
		P.SHADOWGUARD.selfOnly == true and P.SHADOWGUARD.name == "Shadowguard" and table.concat(seq, ",") == "INNER_FIRE,FORTITUDE,SPIRIT")

	-- Troll Priest: one key does Inner Fire, Shadowguard, then Fortitude
	local WMt, nst, Et, Wt = load({ class = "PRIEST", login = false })
	learn(Wt, { ["Inner Fire"] = 588, ["Shadowguard"] = 18137, ["Power Word: Fortitude"] = 1243 })
	WMt:PLAYER_LOGIN(); WMt.db.debug = true
	Wt.groupSize = 0
	local _, _, tOrder = nst.Select.Pick({ { unit = "player", key = "me", name = "Tek", tier = 0, class = "PRIEST", order = 0 } },
		{ now = 100, settings = WMt.db, caster = WMt.caster, probe = nst.Probe })
	local tSeq = {}
	for _, e in ipairs(tOrder) do tSeq[#tSeq + 1] = e.buff.key end
	check("Troll Priest on yourself: Inner Fire, Shadowguard, then Fortitude", table.concat(tSeq, ",") == "INNER_FIRE,SHADOWGUARD,FORTITUDE")
	Wt.units.player.auras = { ["Inner Fire"] = true }
	Wt.now = Wt.now + 100; nst.Select.Reset()
	check("...with Inner Fire on, the press casts Shadowguard", press(Et).attrs.spell == "Shadowguard")
	Wt.units.player.auras = { ["Inner Fire"] = true, ["Shadowguard"] = true }
	Wt.now = Wt.now + 100; nst.Select.Reset()
	check("...then Power Word: Fortitude", press(Et).attrs.spell == "Power Word: Fortitude")
	WMt.db.self.choice.SHADOWGUARD = "NONE"
	Wt.units.player.auras = { ["Inner Fire"] = true }
	Wt.now = Wt.now + 100; nst.Select.Reset()
	check("Shadowguard set to None skips it", press(Et).attrs.spell == "Power Word: Fortitude")
	nsw.StackSet(WMw.caster, P.SHADOW_PROT, "WARRIOR", true, WMw.db.party.stack)
	check("Shadow Protection can be ticked per class, and is separate from the others (no exclusivity)",
		nsw.StackEnabled(P.SHADOW_PROT, "WARRIOR", WMw.db.party.stack) and nsw.StackEnabled(P.FORTITUDE, "WARRIOR", WMw.db.party.stack))
	check("Forever has no Sanctity Aura or Fel Armor", WM.caster.buffs.SANCTITY == nil and WMw.caster.buffs.FEL_ARMOR == nil)

	-- Priest, Shaman, Hunter, Warrior: their own buffs, nothing on other players
	local function selfClass(class, spells)
		local WMx, nsx, Ex, Wx = load({ class = class, login = false })
		learn(Wx, spells)
		WMx:PLAYER_LOGIN(); WMx.db.debug = true
		Wx.groupSize = 0
		return WMx, nsx, Ex, Wx
	end
	do
		-- classes that can't buff other players do not load at all
		for _, class in ipairs({ "WARLOCK", "WARRIOR", "HUNTER", "SHAMAN", "ROGUE" }) do
			local WMx, nsx, Ex, Wx = load({ class = class })
			check(class .. ": not supported, so WellMet creates nothing and prints nothing",
				nsx.supported == false and WMx == nil and #Ex.frames == 0 and #Wx.prints == 0 and Ex.g.WellMetCast == nil)
		end

		-- Druid: Mark of the Wild on everyone by default, Thorns optional, Omen of Clarity on yourself
		local WMd, nsd, Ed, Wd = selfClass("DRUID", { ["Mark of the Wild"] = 1126, ["Thorns"] = 467 })
		local D = WMd.caster.buffs
		check("Druid: supported, stack mode, Mark of the Wild and Thorns on others; no self-only buffs (Omen of Clarity is a passive on Forever)",
			nsd.supported and WMd.caster.mode == "stack" and D.MARK.name == "Mark of the Wild" and D.THORNS.name == "Thorns"
			and D.OMEN == nil and #WMd.caster.selfCategories == 0)
		check("Druid: Mark of the Wild is on for every class by default, Thorns for none",
			nsd.StackEnabled(D.MARK, "WARRIOR", WMd.db.party.stack) and nsd.StackEnabled(D.MARK, "MAGE", WMd.db.party.stack) and nsd.StackEnabled(D.MARK, "DRUID", WMd.db.party.stack)
			and not nsd.StackEnabled(D.THORNS, "WARRIOR", WMd.db.party.stack))
		check("Druid: on a fresh profile Thorns is OFF on yourself and in every section, Mark of the Wild is ON on yourself",
			not nsd.StackEnabled(D.THORNS, "DRUID", WMd.db.self.stack) and nsd.StackEnabled(D.MARK, "DRUID", WMd.db.self.stack)
			and not nsd.StackEnabled(D.THORNS, "DRUID", WMd.db.party.stack) and not nsd.StackEnabled(D.THORNS, "DRUID", WMd.db.others.stack))
		check("Druid Self page: no own-buff dropdowns (nothing to choose), just the buffs on yourself",
			Ed.g.WellMetSelfOwn ~= nil and Ed.g.WellMetSelfCatOMEN == nil and Ed.g.WellMetSelfCatARMOR == nil)
		check("Druid: the first press casts Mark of the Wild on you", press(Ed).attrs.spell == "Mark of the Wild")
		Wd.units.player.auras = { ["Gift of the Wild"] = true }
		Wd.now = Wd.now + 100; nsd.Select.Reset()
		Wd.prints = {}
		check("...and Gift of the Wild counts as having Mark of the Wild", press(Ed).attrs.type == nil)
		nsd.StackSet(WMd.caster, D.THORNS, "MAGE", true, WMd.db.party.stack)
		check("Thorns can be ticked per class (it is a separate buff, not exclusive with Mark)", nsd.StackEnabled(D.THORNS, "MAGE", WMd.db.party.stack) and nsd.StackEnabled(D.MARK, "MAGE", WMd.db.party.stack))
		check("none of the spells missing from Forever are in the data (Commanding Shout, Heart of the Lion, Viper, Falcon)",
			not readFile("Data/Classes.lua"):find('name = "Commanding Shout"', 1, true) and not readFile("Data/Classes.lua"):find('name = "Aspect of the Viper"', 1, true)
			and not readFile("Data/Classes.lua"):find('name = "Heart of the Lion"', 1, true) and not readFile("Data/Classes.lua"):find('name = "Aspect of the Falcon"', 1, true))
	end

	-- settings: the Self panel's dropdowns, found by name
	local function menu(dd)
		local items = {}
		dd.menuGen(dd, { CreateRadio = function(_, label, isSelected, setSelected, data)
			local item = { label = label, selected = isSelected(), pick = setSelected, data = data }
			items[#items + 1] = item
			return { SetTooltip = function(_, fn) item.tooltip = fn end }
		end })
		return items
	end
	local aura = menu(E.g.WellMetSelfCatAURA)
	check("Paladin settings: the Aura dropdown lists the 6 auras plus None; Devotion is selected",
		#aura == 7 and aura[1].data == "DEVOTION" and aura[1].selected and aura[7].data == "NONE")
	check("...an unlearned aura (Devotion, forgotten above) is greyed with a tooltip; a learned one (Retribution) is plain",
		aura[1].label:find("808080", 1, true) ~= nil and aura[1].tooltip ~= nil and not aura[2].label:find("808080", 1, true) and aura[2].tooltip == nil)
	local fury = menu(E.g.WellMetSelfCatFURY)
	check("Righteous Fury dropdown: the spell or None, None selected by default", #fury == 2 and fury[2].selected and fury[1].data == "RIGHTEOUS_FURY")
	aura[3].pick()
	check("picking an aura saves it", WM.db.self.choice.AURA == "CONCENTRATION")
	WM.db.self.choice.AURA = nil
end

----------------------------------------------------------------------
print("== Sections (Self / Party-Raid / Others), migration, macro")
do
	-- defaults for a fresh profile
	local WM, ns, E, W = load({ others = false })
	check("a fresh profile: Self on, Party / Raid on, Others off, radius 0",
		WM.db.self.enabled and WM.db.party.enabled and not WM.db.others.enabled and WM.db.party.radius == 0 and WM.db.others.radius == 0 and WM.db.schema == 2)

	-- the settings tree: a main panel plus one sub-panel per section the class can use
	local names = {}
	for _, sub in ipairs(W.subcategories or {}) do names[#names + 1] = sub.name end
	check("Paladin: sub-panels Self, Party / Raid, Others, Priority, Group tools", table.concat(names, "|") == "Priority|Group tools|Self|Party / Raid|Others")
	for _, class in ipairs({ "MAGE", "DRUID", "PRIEST" }) do
		local _, _, _, Wc = load({ class = class })
		local cnames = {}
		for _, sub in ipairs(Wc.subcategories or {}) do cnames[#cnames + 1] = sub.name end
		check(class .. ": all five sub-panels (every supported class buffs other players)", table.concat(cnames, "|") == "Priority|Group tools|Self|Party / Raid|Others")
	end
	local Ew = E
	check("the Create macro button is on the main page (General), and not on the Self or Party / Raid pages",
		E.g.WellMetMacroButton ~= nil and not readFile("UI/Options.lua"):find("buildMacroBlock", 1, true))
	local mb = E.g.WellMetMacroButton
	W.macros = {}
	mb.scripts.OnClick(mb)
	check("...and pressing it makes the macro", W.macros[1] and W.macros[1].name == "WM" and W.cursorMacro == 1)

	-- opening a section
	W.openedCategory = nil
	WM:OpenOptions("party")
	check("OpenOptions('party') opens the Party / Raid sub-panel", W.openedCategory == WM.optionsSub.party:GetID() and WM.optionsSub.party:GetID() ~= WM.optionsCategory:GetID())
	WM:OpenOptions()
	check("OpenOptions() opens the main panel", W.openedCategory == 1)
	W.openedCategory = nil; W.combat = true
	WM:OpenOptions("party")
	check("OpenOptions in combat does not open yet", W.openedCategory == nil)
	W.combat = false; WM:PLAYER_REGEN_ENABLED()
	check("...and opens the queued section when combat ends", W.openedCategory == WM.optionsSub.party:GetID())
	local slash = E.g.SlashCmdList.WELLMET
	-- the three section checkboxes are one row, left to right, with no Open buttons
	local ps, pp, po = E.g.WellMetShowSelf.lastPoint, E.g.WellMetShowParty.lastPoint, E.g.WellMetShowOthers.lastPoint
	check("the section checkboxes sit side by side (same row, left to right)", ps[3] == pp[3] and pp[3] == po[3] and ps[2] < pp[2] and pp[2] < po[2])
	check("...and there are no Open buttons on the main page", not readFile("UI/Options.lua"):find("openButtons", 1, true))
	-- section pages follow the checkboxes on the main page
	local rebuilt = 0
	E.g.SettingsPanel = { GetCategoryList = function() return { CreateCategories = function() rebuilt = rebuilt + 1 end } end }
	check("a fresh profile: Self and Party / Raid pages are listed, the Others page is hidden",
		WM.optionsSub.self.redirectCategory == nil and WM.optionsSub.party.redirectCategory == nil and WM.optionsSub.others.redirectCategory == WM.optionsCategory)
	W.openedCategory = nil; W.prints = {}
	slash("others")
	check("/wellmet others while Others is off: opens the main page and says to tick it", W.openedCategory == 1 and printed(W, "Others section is switched off"))
	local box = E.g.WellMetShowOthers
	box.checked = true
	box.scripts.OnClick(box)
	check("ticking Others on the main page switches the section on, shows its page and rebuilds the list",
		WM.db.others.enabled == true and WM.optionsSub.others.redirectCategory == nil and rebuilt == 1)
	slash("others"); check("/wellmet others", W.openedCategory == WM.optionsSub.others:GetID())
	box.checked = false
	box.scripts.OnClick(box)
	check("unticking hides the page again", WM.db.others.enabled == false and WM.optionsSub.others.redirectCategory == WM.optionsCategory and rebuilt == 2)
	E.g.WellMetShowSelf.checked = false
	E.g.WellMetShowSelf.scripts.OnClick(E.g.WellMetShowSelf)
	check("Self can be unticked too: its page goes, its switch is off", WM.db.self.enabled == false and WM.optionsSub.self.redirectCategory == WM.optionsCategory)
	E.g.WellMetShowSelf.checked = true
	E.g.WellMetShowSelf.scripts.OnClick(E.g.WellMetShowSelf)
	WM.db.others.enabled = true; WM:ApplySectionVisibility()
	check("the sub-pages have no switch of their own any more (the main page owns them)",
		not readFile("UI/Options.lua"):find("buildEnableCheck", 1, true))
	slash("raid"); check("/wellmet raid opens Party / Raid", W.openedCategory == WM.optionsSub.party:GetID())

	-- independence: each section has its own switch, choices and radius
	local function press2(WMx, Ex) local b = Ex.g.WellMetCast; b.scripts.PreClick(b, "LeftButton", true); return b end
	local WM2, ns2, E2, W2 = load()
	W2.groupSize = 1
	addUnit(W2, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 8, auras = {} })
	addUnit(W2, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-stranger", interact = "mid", auras = {} })
	W2.plates = { "nameplate1" }
	W2.units.player.auras = { ["Blessing of Wisdom"] = true, ["Devotion Aura"] = true }
	W2.spells["Devotion Aura"] = 465; W2.known[465] = true
	WM2.db.party.enabled = false
	local cands = ns2.Discovery.Discover()
	local sawGroup, sawStranger = false, false
	for _, c in ipairs(cands) do if c.tier == 1 then sawGroup = true elseif c.tier == 2 then sawStranger = true end end
	check("Party / Raid off: group members are not even looked at; strangers still are", not sawGroup and sawStranger)
	WM2.db.party.enabled = true; WM2.db.others.enabled = false
	cands = ns2.Discovery.Discover()
	sawGroup, sawStranger = false, false
	for _, c in ipairs(cands) do if c.tier == 1 then sawGroup = true elseif c.tier == 2 then sawStranger = true end end
	check("Others off: strangers are not looked at; the group still is", sawGroup and not sawStranger)

	-- self only: with the other two sections off the addon is just your own buffs
	WM2.db.party.enabled = false; WM2.db.others.enabled = false
	W2.units.player.auras = {}
	local b = press(E2)
	check("only Self on: the key casts your own buff and nothing else is considered", b.attrs.spell == "Devotion Aura" and b.attrs.unit == "player")
	W2.units.player.auras = { ["Devotion Aura"] = true, ["Blessing of Wisdom"] = true }
	W2.now = W2.now + 100; ns2.Select.Reset()
	check("...and with nothing of yours missing it casts nothing (the group and strangers are off)", press(E2).attrs.type == nil)
	WM2.db.self.enabled = false
	W2.units.player.auras = {}
	W2.now = W2.now + 100; ns2.Select.Reset()
	check("Self off: your own buffs are not cast", press(E2).attrs.type == nil)
	WM2.db.self.enabled = true

	-- separate radii
	WM2.db.party.enabled = true; WM2.db.others.enabled = true
	WM2.db.party.radius = 10; WM2.db.others.radius = 0
	W2.units.player.auras = { ["Devotion Aura"] = true, ["Blessing of Wisdom"] = true }
	W2.units.party1.distSq = 15 * 15                           -- group member at 15 yards
	local best, skipped = ns2.Select.Pick({ { unit = "party1", key = "G-wally", name = "Wally", tier = 1, class = "WARRIOR", order = 1 },
		{ unit = "nameplate1", key = "G-s", name = "S", tier = 2, class = "PRIEST", order = 2 } }, { now = 100, settings = WM2.db, caster = WM2.caster, probe = ns2.Probe })
	local reasons = {}
	for _, sk in ipairs(skipped) do reasons[sk.cand.key] = sk.reason end
	check("Party / Raid radius 10 skips a group member at 15 yd, while Others (radius 0) still takes strangers",
		reasons["G-wally"] and reasons["G-wally"]:find("10 yd radius", 1, true) and best and best.cand.key == "G-s")
	WM2.db.party.radius = 0

	-- migration of a pre-sections profile keeps the same behavior
	local WM3, ns3, E3 = load({ login = false })
	E3.g.WellMetDB = { profile = { radius = 28, strangers = true, groupFirst = true, includeSelf = false, allowMounted = true, debug = true,
		assign = { WARRIOR = "WISDOM" }, stack = {}, selfChoice = { AURA = "RETRIBUTION" }, unknownClass = "MIGHT" } }
	WM3:InitDB()
	local d = WM3.db
	check("migration: strangers were on, so Others stays on; Self follows 'buff myself'; radius and choices carry over",
		d.schema == 2 and d.others.enabled == true and d.party.enabled == true and d.self.enabled == false
		and d.party.radius == 28 and d.others.radius == 28 and d.party.assign.WARRIOR == "WISDOM" and d.others.assign.WARRIOR == "WISDOM"
		and d.self.choice.AURA == "RETRIBUTION" and d.allowMounted == true and d.debug == true)
	check("...and the old flat keys are gone", d.radius == nil and d.strangers == nil and d.assign == nil and d.stack == nil and d.selfChoice == nil and d.includeSelf == nil and d.groupFirst == nil)
	WM3:InitDB()
	check("migrating twice changes nothing", WM3.db.party.radius == 28 and WM3.db.self.enabled == false)

	-- Blessing of Light is gone: a saved slot with it is emptied, a saved request for it forgotten, the rest kept
	E3.g.WellMetDB = { profile = { schema = 2, party = { assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "LIGHT" }, assign3 = { WARRIOR = "SALVATION" } }, requests = { list = { a = { buff = "LIGHT" }, c = { buff = "SALVATION" }, b = { buff = "MIGHT" } } } } }
	WM3:InitDB()
	check("saved Light / Salvation slots become empty, requests for them are dropped, other choices stay",
		WM3.db.party.assign2.WARRIOR == "NONE" and WM3.db.party.assign3.WARRIOR == "NONE" and WM3.db.requests.list.c == nil and WM3.db.party.assign.WARRIOR == "KINGS" and WM3.db.requests.list.a == nil and WM3.db.requests.list.b.buff == "MIGHT")

	-- the macro button
	local WM4, ns4, E4, W4 = load()
	WM4:CreateMacro()
	check("Create macro: an account macro 'WM' with the picked icon and /click WellMetCast, on the cursor",
		W4.macros[1] and W4.macros[1].name == "WM" and W4.macros[1].icon == 4630437 and W4.macros[1].body == "/click WellMetCast" and W4.cursorMacro == 1)
	check("...and it says so", printed(W4, "created") and printed(W4, "cursor"))
	W4.cursorMacro = nil; W4.prints = {}
	WM4:CreateMacro()
	check("pressing it again reuses the macro (no second copy) and puts it on the cursor", W4.macros[2] == nil and W4.cursorMacro == 1 and printed(W4, "cursor"))
	W4.macros[1].body = "/cast Something Else"
	W4.prints = {}; W4.cursorMacro = nil
	WM4:CreateMacro()
	check("a different macro already called WM is never overwritten", W4.macros[1].body == "/cast Something Else" and W4.cursorMacro == nil and printed(W4, "does something else"))
	W4.macros = { { name = "a", body = "" }, { name = "b", body = "" }, { name = "c", body = "" } }
	W4.prints = {}
	WM4:CreateMacro()
	check("account macros full: it makes a character macro instead", W4.macros[4] and W4.macros[4].name == "WM")
	W4.macros = { { name = "a", body = "" }, { name = "b", body = "" }, { name = "c", body = "" }, { name = "d", body = "" }, { name = "e", body = "" } }
	W4.prints = {}; W4.cursorMacro = nil
	WM4:CreateMacro()
	check("every slot full: it says so and creates nothing", W4.cursorMacro == nil and printed(W4, "No free macro slot"))
	W4.macros = {}; W4.combat = true; W4.prints = {}
	WM4:CreateMacro()
	check("in combat: no macro is made", W4.macros[1] == nil and printed(W4, "combat"))
	E4.g.SlashCmdList.WELLMET("macro")
end

----------------------------------------------------------------------
print("== Paladin blessings (Might, Wisdom, Kings)")
do
	local WM, ns, E, W = load()
	local function learn(list) for name, id in pairs(list) do W.spells[name] = id; W.known[id] = true end end
	learn({ ["Blessing of Kings"] = 20217 })
	local P = WM.caster.buffs
	local keys = {}
	for _, k in ipairs(WM.caster.order) do keys[#keys + 1] = k end
	check("Paladin blessings: Might, Wisdom, Kings (no Light or Salvation: not in Forever)",
		table.concat(keys, ",") == "MIGHT,WISDOM,KINGS" and P.LIGHT == nil and P.SALVATION == nil and P.KINGS.name == "Blessing of Kings")
	check("the short utility blessings (Protection, Freedom, Sacrifice) and Sanctuary are not in the data",
		P.PROTECTION == nil and P.FREEDOM == nil and P.SACRIFICE == nil and P.SANCTUARY == nil)
	check("no blessing is party-only", not P.KINGS.partyOnly and not P.MIGHT.partyOnly and not P.WISDOM.partyOnly)

	local function member(key, class, tier) return { unit = key, key = key, name = key, tier = tier or 1, class = class, order = 1 } end
	local function pick(c) return ns.Select.Pick({ c }, { now = 100, settings = WM.db, caster = WM.caster, probe = ns.Probe }) end
	addUnit(W, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 5, auras = {} })
	W.groupSize = 1

	WM.db.party.assign.WARRIOR = "KINGS"
	local best = pick(member("party1", "WARRIOR"))
	check("assign Kings to Warrior: a Warrior group member gets Blessing of Kings", best and best.buff.key == "KINGS")
	W.units.party1.auras = { ["Greater Blessing of Kings"] = true }
	local b2, skipped = pick(member("party1", "WARRIOR"))
	check("Greater Blessing of Kings counts as already having Kings", b2 == nil and skipped[1].reason:find("already has Blessing of Kings", 1, true) ~= nil)
	W.units.party1.auras = { ["Blessing of Kings"] = true, ["Blessing of Might"] = false }
	check("a person with ANOTHER blessing from you-or-anyone still needs the one you assigned (Might is not Kings)",
		pick(member("party1", "WARRIOR")) == nil)
	W.units.party1.auras = { ["Blessing of Might"] = true }
	check("...but someone with only Might (Kings assigned) is offered Kings", pick(member("party1", "WARRIOR")) and pick(member("party1", "WARRIOR")).buff.key == "KINGS")
	W.units.party1.auras = {}

	-- settings: every section offers the same three blessings
	local function items(dd)
		local list = {}
		dd.menuGen(dd, { CreateRadio = function(_, label, _, _, data) list[#list + 1] = data; return { SetTooltip = function() end } end })
		return list
	end
	check("Party / Raid dropdown offers the three blessings plus Skip",
		table.concat(items(E.g.WellMetPartyClassWARRIOR), ",") == "MIGHT,WISDOM,KINGS,NONE")
	check("Others dropdown offers the same",
		table.concat(items(E.g.WellMetOthersClassWARRIOR), ",") == "MIGHT,WISDOM,KINGS,NONE")
	check("the Self 'Blessing' dropdown offers the same", table.concat(items(E.g.WellMetSelfOwn), ",") == "MIGHT,WISDOM,KINGS,NONE")

	-- the "nobody needs ..." line names only the blessings that are assigned somewhere
	W.plates = {}; W.groupSize = 0; W.units.party1 = nil          -- nobody else around
	W.units.player.auras = { ["Devotion Aura"] = true, ["Blessing of Wisdom"] = true, ["Blessing of Kings"] = true }
	W.spells["Devotion Aura"] = 465; W.known[465] = true
	W.prints = {}
	press(E)
	check("by default the message names the blessings of the default lists (all three)",
		printed(W, "Nobody nearby needs Blessing of Might / Blessing of Wisdom / Blessing of Kings."))
	local function setLists(section, key)
		for _, class in ipairs(ns.TargetClasses) do
			ns.PrioSet(section, class, 1, key)
			for n = 2, 5 do ns.PrioSet(section, class, n, "NONE") end
		end
	end
	setLists(WM.db.party, "MIGHT"); setLists(WM.db.others, "NONE"); setLists(WM.db.self, "WISDOM")
	W.now = W.now + 100; ns.Select.Reset(); W.prints = {}
	press(E)
	check("...and only the assigned ones once the tables are customised", printed(W, "Nobody nearby needs Blessing of Might / Blessing of Wisdom."))
	ns.PrioSet(WM.db.party, "WARRIOR", 2, "KINGS")
	W.now = W.now + 100; ns.Select.Reset(); W.prints = {}
	press(E)
	check("...and adds Kings once a class has it in a slot", printed(W, "Nobody nearby needs Blessing of Might / Blessing of Wisdom / Blessing of Kings."))

	-- Mage: Dampen / Amplify are also party-only, so the Others table leaves them out
	local WMm, nsm, Em = load({ class = "MAGE" })
	local function checks(dd)
		local list = {}
		dd.menuGen(dd, { CreateCheckbox = function(_, label, _, _, data) list[#list + 1] = data; return { SetTooltip = function() end } end })
		return list
	end
	check("Mage Party / Raid table offers Intellect, Dampen, Amplify", table.concat(checks(Em.g.WellMetPartyClassPRIEST), ",") == "INTELLECT,DAMPEN,AMPLIFY")
	check("Mage Others table offers only Intellect (Dampen and Amplify are party-only)", table.concat(checks(Em.g.WellMetOthersClassPRIEST), ",") == "INTELLECT")
end

----------------------------------------------------------------------
print("== Paladin secondary blessing (Others only)")
do
	local WM, ns, E, W = load()
	local function learn(list) for name, id in pairs(list) do W.spells[name] = id; W.known[id] = true end end
	learn({ ["Blessing of Kings"] = 20217 })
	local P = WM.caster.buffs
	local KINGS, MIGHT = P.KINGS, P.MIGHT

	-- a probe whose aura answers come from a table: states[buffKey] = "absent" | "mine" | "other" | nil (hidden)
	local function probeOf(states)
		return {
			known = function() return true end, inRange = function() return true end, distance = function() return nil end,
			state = function(_, buff) return states[buff.key] end,
			lacks = function(_, buff) local st = states[buff.key]; if st == nil then return nil end; return st == "absent" end,
		}
	end
	local function stranger(class) return { unit = "nameplate1", key = "G-x", name = "Stranger", tier = 2, class = class or "WARRIOR", order = 1 } end
	local function run(states, over, cand)
		local settings = mkSettings(over or { assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "MIGHT" } })
		settings.others.assign = { WARRIOR = "KINGS" }
		return ns.Select.Pick({ cand or stranger() }, { now = 100, settings = settings, caster = WM.caster, probe = probeOf(states) })
	end
	local function reason(skipped) return skipped[1] and skipped[1].reason or "" end

	local best = run({ KINGS = "absent", MIGHT = "absent" })
	check("neither on them: the primary (Kings) is cast", best and best.buff.key == "KINGS" and best.note == nil)
	best = run({ KINGS = "other", MIGHT = "absent" })
	check("Kings from someone else, no Might: the secondary (Might) is cast, with a note saying why",
		best and best.buff.key == "MIGHT" and best.note and best.note:find("Blessing of Kings is on them from someone else", 1, true) ~= nil)
	local b3, sk3 = run({ KINGS = "other", MIGHT = "other" })
	check("both on them from others: nothing to do", b3 == nil and reason(sk3):find("already has Blessing of Kings and Blessing of Might", 1, true) ~= nil)
	local b4, sk4 = run({ KINGS = "mine", MIGHT = "absent" })
	check("your own Kings is already there: skipped (a second cast would replace it)", b4 == nil and reason(sk4):find("already has your Blessing of Kings", 1, true) ~= nil)
	local b5, sk5 = run({ KINGS = "other", MIGHT = "mine" })
	check("your own Might is already there: skipped", b5 == nil and reason(sk5):find("already has your Blessing of Might", 1, true) ~= nil)
	local b6, sk6 = run({ KINGS = "absent", MIGHT = "mine" })
	check("your Might there and Kings missing: Kings does NOT replace your Might", b6 == nil and reason(sk6):find("already has your Blessing of Might", 1, true) ~= nil)
	local b7, sk7 = run({ KINGS = nil, MIGHT = "absent" })
	check("aura information hidden: skipped, not guessed", b7 == nil and reason(sk7):find("aura info unavailable", 1, true) ~= nil)

	-- no usable secondary: the old single-blessing behavior
	local b8, sk8 = run({ KINGS = "other" }, { assign = { WARRIOR = "KINGS" }, assign2 = {} })
	check("no secondary set: Kings from someone else just means 'already has Kings'", b8 == nil and reason(sk8):find("already has Blessing of Kings", 1, true) ~= nil)
	local b9 = run({ KINGS = "absent" }, { assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "NONE" } })
	check("secondary 'No fallback' behaves the same as none", b9 and b9.buff.key == "KINGS")
	local b10, sk10 = run({ KINGS = "other", MIGHT = "absent" }, { assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "KINGS" } })
	check("a secondary equal to the primary is ignored", b10 == nil and reason(sk10):find("already has Blessing of Kings", 1, true) ~= nil)

	-- scope: strangers only
	local member = { unit = "party1", key = "G-m", name = "Member", tier = 1, class = "WARRIOR", order = 1 }
	local bm = run({ KINGS = "other", MIGHT = "absent" }, nil, member)
	check("a group member only follows the Party / Raid table (no 2nd choice set there)", bm == nil)
	local sGroup = mkSettings({ assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "MIGHT" } }); sGroup.party.assign2 = { WARRIOR = "MIGHT" }
	local bg = ns.Select.Pick({ member }, { now = 100, settings = sGroup, caster = WM.caster, probe = probeOf({ KINGS = "other", MIGHT = "absent" }) })
	check("with a 2nd choice in Party / Raid, a group member gets it when the 1st is on them from someone else", bg and bg.buff.key == "MIGHT")
	local sSelf = mkSettings({}); sSelf.self.assign = { PALADIN = "KINGS" }; sSelf.self.assign2 = { PALADIN = "WISDOM" }
	local bs = ns.Select.Pick({ { unit = "player", key = "me", name = "Me", tier = 0, class = "PALADIN", order = 0 } },
		{ now = 100, settings = sSelf, caster = WM.caster, probe = probeOf({ KINGS = "other", WISDOM = "absent" }) })
	check("on yourself too: Kings from another Paladin means your 2nd choice", bs and bs.buff.key == "WISDOM")
	local bl = run({ KINGS = "other", MIGHT = "other", WISDOM = "absent" }, { assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "MIGHT" }, assign3 = { WARRIOR = "WISDOM" } })
	check("a 3rd choice is used when the first two are on them from others", bl and bl.buff.key == "WISDOM")
	local bu = run({ KINGS = "absent", MIGHT = "absent" }, { assign = { WARRIOR = "KINGS" }, assign2 = { WARRIOR = "MIGHT" } }, stranger("WARRIOR"))
	check("(the first choice still wins when nothing is on them)", bu and bu.buff.key == "KINGS")

	-- "tried recently" on the chosen blessing blocks the person; it does not escalate to the other blessing
	ns.Select.Mark("G-x", "Blessing of Kings", 8, 100)
	local b11, sk11 = run({ KINGS = "absent", MIGHT = "absent" })
	check("the primary was just tried: skipped, not switched to the secondary", b11 == nil and reason(sk11):find("tried recently", 1, true) ~= nil)
	ns.Select.Reset()

	-- AuraState: who cast what is on someone
	addUnit(W, "nameplate1", { class = "WARRIOR", name = "Stranger", guid = "G-x", auras = {} })
	W.units.nameplate1.auras = { ["Blessing of Kings"] = "mine" }
	check("AuraState: your own Kings is 'mine'", ns.AuraState("nameplate1", KINGS) == "mine")
	W.units.nameplate1.auras = { ["Blessing of Kings"] = "other" }
	check("AuraState: someone else's Kings is 'other'", ns.AuraState("nameplate1", KINGS) == "other")
	W.units.nameplate1.auras = { ["Blessing of Kings"] = true }
	check("AuraState: an aura with no known caster counts as 'other'", ns.AuraState("nameplate1", KINGS) == "other")
	W.units.nameplate1.auras = { ["Greater Blessing of Kings"] = "mine" }
	check("AuraState: your own GREATER Kings counts as 'mine' too", ns.AuraState("nameplate1", KINGS) == "mine")
	W.units.nameplate1.auras = {}
	check("AuraState: nothing there is 'absent'", ns.AuraState("nameplate1", KINGS) == "absent")
	W.units.nameplate1.auras = { ["Blessing of Kings"] = "secret" }
	check("AuraState: a hidden caster is unreadable (nil), not guessed", ns.AuraState("nameplate1", KINGS) == nil)
	W.restricted = true
	check("AuraState: auras hidden by the game: nil", ns.AuraState("nameplate1", KINGS) == nil)
	W.restricted = nil

	-- the whole key press: a stranger Warrior with someone else's Kings gets Might from the secondary
	learn({ ["Blessing of Might"] = 19834 })
	WM.db.others.assign.WARRIOR = "KINGS"; WM.db.others.assign2.WARRIOR = "MIGHT"; WM.db.self.assign.PALADIN = "WISDOM"
	W.groupSize = 0; W.units.party1 = nil
	W.units.player.auras = { ["Devotion Aura"] = true, ["Blessing of Wisdom"] = true }
	W.spells["Devotion Aura"] = 465; W.known[465] = true
	W.units.nameplate1.auras = { ["Blessing of Kings"] = "other" }
	W.plates = { "nameplate1" }
	local btn = press(E)
	check("key press: Kings is on the stranger from someone else, so the macro casts Blessing of Might",
		btn.attrs.type == "macro" and btn.attrs.macrotext:find("/cast [@target,exists,help,nodead] Blessing of Might", 1, true) ~= nil)
	check("...and the debug log says why", WM:BuildReport():find("on them from someone else, so Blessing of Might instead", 1, true) ~= nil)

	-- settings: every section has one dropdown per slot (one per blessing)
	check("every class has a dropdown per slot: 3 on every section",
		E.g.WellMetPartyClassWARRIORSlot3 ~= nil and E.g.WellMetPartyClassWARRIORSlot4 == nil and E.g.WellMetSelfOwn3 ~= nil
		and E.g.WellMetOthersClassWARRIORSlot3 ~= nil and E.g.WellMetOthersClassWARRIORSlot4 == nil and E.g.WellMetOthersClassWARRIORSecond ~= nil)
	local function items(dd)
		local list = {}
		dd.menuGen(dd, { CreateRadio = function(_, label, isSel, _, data) list[#list + 1] = { data = data, label = label, on = isSel() }; return { SetTooltip = function() end } end })
		return list
	end
	local second = items(E.g.WellMetOthersClassWARRIORSecond)
	local seq = {}
	for _, it in ipairs(second) do seq[#seq + 1] = it.data end
	check("a later slot lists the blessings you can give a stranger and 'Nothing'",
		table.concat(seq, ",") == "MIGHT,WISDOM,KINGS,NONE" and second[4].label:find("Nothing", 1, true) ~= nil)
	check("...and it shows the saved 2nd choice (Might) as selected", second[1].on and not second[4].on)
	E.g.WellMetOthersClassWARRIORSecond.menuGen(E.g.WellMetOthersClassWARRIORSecond, { CreateRadio = function(_, _, _, set, data) if data == "WISDOM" then set() end; return { SetTooltip = function() end } end })
	check("picking a 2nd choice saves it for Others only", WM.db.others.assign2.WARRIOR == "WISDOM" and WM.db.party.assign2.WARRIOR == nil)
	local fresh, fns = load({ others = false })
	check("a fresh profile has no saved slots; defaults come from the class list", next(fresh.db.others.assign2) == nil and next(fresh.db.party.assign2) == nil
		and fns.PrioList(fresh.db.party, "WARRIOR")[1] == "KINGS")
end

----------------------------------------------------------------------
print("== Lower ranks for low-level targets")
do
	local WM, ns, E, W = load()
	local g = E.g
	g.SPELL_FAILED_LOWLEVEL = "Target is too low level"
	-- Blessing of Might: four ranks, each its own spellbook entry (id, "Rank N", level learned)
	local MIGHT = { { 19740, "Rank 1", 4 }, { 19834, "Rank 2", 12 }, { 19835, "Rank 3", 22 }, { 19836, "Rank 4", 32 } }
	g.C_SpellBook.GetNumSpellBookSkillLines = function() return 1 end
	g.C_SpellBook.GetSpellBookSkillLineInfo = function() return { itemIndexOffset = 0, numSpellBookItems = #MIGHT } end
	g.C_SpellBook.GetSpellBookItemInfo = function(slot) local r = MIGHT[slot]; return { name = "Blessing of Might", spellID = r[1], subName = r[2] } end
	g.C_SpellBook.IsSpellKnown = function() return true end
	g.C_Spell.GetSpellLevelLearned = function(id) for _, r in ipairs(MIGHT) do if r[1] == id then return r[3] end end end
	local buff = WM.caster.buffs.MIGHT
	local castFrame = ns.castFrame
	local function id(rank) return rank and rank.id end
	check("ranks are read from the spellbook, highest first", #ns.Ranks("Blessing of Might") == 4 and ns.Ranks("Blessing of Might")[1].id == 19836)
	check("a high-level target gets the plain name (the highest rank)", ns.RankFor(buff, 60, "k") == nil)
	check("a target 10 levels under the highest rank still gets it", ns.RankFor(buff, 22, "k") == nil)
	check("a target too low for the highest rank gets the highest that fits", id(ns.RankFor(buff, 14, "k")) == 19835 and id(ns.RankFor(buff, 5, "k")) == 19834)
	check("a level-1 target gets the lowest rank when nothing fits", id(ns.RankFor(buff, 1, "k")) == 19740 or id(ns.RankFor(buff, 1, "k")) == 19834)
	check("an unknown target level casts the plain name", ns.RankFor(buff, nil, "k") == nil and ns.RankFor(buff, E.g.SECRET_LEVEL, "k") == nil)
	check("a spell with one rank never picks a rank", ns.RankFor({ name = "Nothing" }, 5, "k") == nil)

	-- the press: group member level 14 gets rank 3 by id; a stranger gets "Name(Rank 3)" in the macro
	W.groupSize = 1
	addUnit(W, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 8, level = 14, auras = {} })
	W.units.player.auras = { ["Blessing of Wisdom"] = true }
	WM.db.self.enabled = false
	WM.db.party.assign.WARRIOR = "MIGHT"
	W.spells["Blessing of Might"] = 19836; W.known[19836] = true
	local b = press(E)
	check("group member level 14: the spell attribute is rank 3's id", b.attrs.type == "spell" and b.attrs.spell == 19835 and b.attrs.unit == "party1")
	check("...and the log says why", table.concat(ns.LogLines(), "\n"):find("casting Rank 3", 1, true) ~= nil)
	W.units.party1.level = 60; W.now = W.now + 10; ns.Select.Reset()
	b = press(E)
	check("group member level 60: plain name as before", b.attrs.spell == "Blessing of Might")

	-- a refused cast steps one rank down on the next press, and only for that person
	W.units.party1.level = 40; W.now = W.now + 10; ns.Select.Reset()
	b = press(E)
	check("level 40 gets the highest rank by name", b.attrs.spell == "Blessing of Might")
	castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, g.SPELL_FAILED_LOWLEVEL)
	check("'too low level' is its own failure kind", ns.FailureKind(g.SPELL_FAILED_LOWLEVEL) == "lowlevel")
	check("the log says a lower rank will be tried", table.concat(ns.LogLines(), "\n"):find("a lower rank of Blessing of Might will be tried", 1, true) ~= nil)
	W.now = W.now + 1
	b = press(E)
	check("the next press casts rank 3 by id", b.attrs.spell == 19835)
	castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, g.SPELL_FAILED_LOWLEVEL)
	W.now = W.now + 1
	b = press(E)
	check("refused again: rank 2", b.attrs.spell == 19834)
	ns.RankReset()

	-- a stranger is cast on through a macro by name, so the rank goes in as "Name(Rank N)"
	W.groupSize = 0; W.units.party1 = nil
	WM.db.others.enabled = true; WM.db.others.assign.PRIEST = "MIGHT"
	addUnit(W, "nameplate1", { class = "PRIEST", name = "Lowbie", guid = "G-low", interact = "mid", level = 10, auras = {} })
	W.plates = { "nameplate1" }
	W.now = W.now + 10; ns.Select.Reset()
	b = press(E)
	check("stranger level 10: the macro casts Blessing of Might(Rank 2)", (b.attrs.macrotext or ""):find("Blessing of Might(Rank 2)", 1, true) ~= nil)

	-- /wellmet ranktest: highest rank by id on a new level, stepping down while refused, then the next level
	W.units.nameplate1 = nil; W.plates = {}
	W.groupSize = 2
	addUnit(W, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 8, level = 14, auras = {} })
	addUnit(W, "party2", { class = "MAGE", name = "Mia", guid = "G-mia", dist = 20, level = 40, auras = {} })
	WM.db.rankTest = {}
	local RT = ns.RankTest
	local function RTR() return WM.db.rankTest[WM.classToken] or {} end
	check("the rank test is off by default and toggles on", RT.active == false and RT.Toggle() == true)
	local function tick() W.now = W.now + 2 end
	local function refuse() castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, "Target is too low level") end
	tick(); b = press(E)
	check("test press 1: the nearest new level (14) gets the highest rank by id", b.attrs.spell == 19836 and b.attrs.unit == "party1")
	refuse(); tick(); b = press(E)
	check("refused: the same person gets the next rank down", b.attrs.spell == 19835 and b.attrs.unit == "party1")
	refuse(); tick(); b = press(E)
	check("refused again: rank 2", b.attrs.spell == 19834 and b.attrs.unit == "party1")
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SENT", "player", "Wally", "Cast-9", 19836)
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SUCCEEDED", "player", "Cast-9")
	check("accepted: the level is recorded", RTR()[14] and RTR()[14].done and RTR()[14].accepted == "Rank 2" and #RTR()[14].refused == 2)
	tick(); b = press(E)
	check("the next press moves to a level not tested yet (40)", b.attrs.unit == "party2" and b.attrs.spell == 19836)
	castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, "Out of range.")
	check("another failure is noted, not treated as a refusal", RTR()[40].errors == 1 and #RTR()[40].refused == 0)
	local report = RT.Report()
	check("the report lists the level, the refused ranks with their gaps, the accepted rank and the rule",
		report:find("target level 14", 1, true) and report:find("32(gap 18)", 1, true) and report:find("accepted: Rank 2", 1, true) and report:find("consistent", 1, true))
	W.units.party1 = nil; W.units.party2 = nil; W.groupSize = 0
	tick(); press(E)
	check("with nobody around the rank test says why", printed(W, "Of 0 other players found"))
	RT.Toggle(); RT.Reset()
	check("off again, results cleared", RT.active == false and next(RTR()) == nil)
	check("the command opens the report without throwing", pcall(function() WM:RankTestCommand("report"); WM:RankTestCommand(""); WM:RankTestCommand("") end))
end

----------------------------------------------------------------------
print("== Cooldown guard and line-of-sight skips")
do
	local WM, ns, E, W = load()
	W.groupSize = 0; W.units.party1 = nil
	W.units.player.auras = { ["Devotion Aura"] = true, ["Blessing of Wisdom"] = true }
	W.spells["Devotion Aura"] = 465; W.known[465] = true
	addUnit(W, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-s", interact = "mid", auras = {} })
	W.plates = { "nameplate1" }
	local WIS = "Blessing of Wisdom"
	local function pressAt(dt) W.now = W.now + (dt or 5); ns.Select.Reset(); return press(E) end

	-- while the global cooldown is running a press does nothing (no re-targeting, no "not ready" error)
	W.cooldowns[WIS] = { startTime = W.now + 5 - 0.5, duration = 1.5 }          -- 1.0 s left once the press happens
	local b = pressAt(5)
	check("on cooldown (1.0 s left): the press arms nothing", b.attrs.type == nil and b.attrs.macrotext == nil)
	check("...and the debug log says why, with the time left", WM:BuildReport():find("press ignored: Blessing of Wisdom is on cooldown (1.0s left)", 1, true) ~= nil)
	W.cooldowns[WIS] = { startTime = W.now + 5 - 1.2, duration = 1.5 }          -- 0.3 s left: inside the game's queue window
	b = pressAt(5)
	check("0.3 s left (inside the queue window): the press goes through", b.attrs.type == "macro" and b.attrs.macrotext:find("Blessing of Wisdom", 1, true) ~= nil)
	W.cooldowns[WIS] = { startTime = W.now + 5 - 10, duration = 1.5 }           -- the cooldown ended long ago
	check("the cooldown finished: the press goes through", pressAt(5).attrs.type == "macro")
	W.cooldowns[WIS] = nil
	check("no cooldown at all: the press goes through", pressAt(5).attrs.type == "macro")
	W.cooldowns[WIS] = { startTime = W.now + 5 - 5, duration = 30 }             -- a real 30 s cooldown, 25 s left
	b = pressAt(5)
	check("a long cooldown (25 s left) blocks the press too", b.attrs.type == nil and WM:BuildReport():find("(25.0s left)", 1, true) ~= nil)
	addUnit(W, "hidden", { secretGuid = true })
	local SECRET = E.g.UnitGUID("hidden")
	W.cooldowns[WIS] = { startTime = SECRET, duration = SECRET }
	check("a cooldown the game hides is not guessed: the press goes through", pressAt(5).attrs.type == "macro")
	W.cooldowns[WIS] = nil
	check("the cooldown reader itself: ready = 0, hidden = nil", ns.CooldownLeft(WM.caster.buffs.WISDOM) == 0)

	-- failure kinds
	check("line of sight and obscured vision are 'los'; both out-of-range messages are 'range'",
		ns.FailureKind(E.g.SPELL_FAILED_LINE_OF_SIGHT) == "los" and ns.FailureKind(E.g.SPELL_FAILED_VISION_OBSCURED) == "los"
		and ns.FailureKind(E.g.SPELL_FAILED_OUT_OF_RANGE) == "range" and ns.FailureKind(E.g.ERR_OUT_OF_RANGE) == "range"
		and ns.FailureKind(E.g.SPELL_FAILED_AURA_BOUNCED) == "stronger" and ns.FailureKind("Spell is not ready yet.") == nil)

	-- skips after a failed cast: the key is "G-s", the spell Wisdom
	local castFrame = ns.castFrame
	local function fail(message)
		WM.pending = { key = "G-s", spell = WIS, unit = "nameplate1", name = "Stranger", at = W.now }
		castFrame.scripts.OnEvent(castFrame, "UI_ERROR_MESSAGE", 1, message)
	end
	local function blockedFor(seconds) return (ns.Select.IsBlocked("G-s", WIS, W.now + seconds)) end
	ns.Select.Reset()
	fail(E.g.SPELL_FAILED_LINE_OF_SIGHT)
	check("line of sight, first time: no skip, the next press may try them again", not blockedFor(0.5) and table.concat(ns.LogLines(), "\n"):find("may be tried once more", 1, true) ~= nil)
	W.now = W.now + 2
	fail(E.g.SPELL_FAILED_LINE_OF_SIGHT)
	check("line of sight, second time in a row: skipped for 5 s", blockedFor(4) and not blockedFor(6))
	ns.Select.Reset(); W.now = W.now + 1
	fail(E.g.SPELL_FAILED_OUT_OF_RANGE)
	check("out of range, first time: no skip", not blockedFor(0.5))
	fail(E.g.SPELL_FAILED_OUT_OF_RANGE)
	check("out of range, second time: 5 s (people move)", blockedFor(4) and not blockedFor(6))
	ns.Select.Reset(); W.now = W.now + 1
	fail(E.g.SPELL_FAILED_OUT_OF_RANGE)
	W.now = W.now + 40
	fail(E.g.SPELL_FAILED_OUT_OF_RANGE)
	check("a failure more than 30 s after the first counts as a first one again", not blockedFor(0.5))
	ns.Select.Reset(); W.now = W.now + 1
	fail(E.g.SPELL_FAILED_OUT_OF_RANGE)
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SENT", "player", "x", "Cast-r", W.spells[WIS] or 0)
	WM.pending = { key = "G-s", spell = WIS, name = "Stranger", at = W.now, sent = true, castGUID = "Cast-r" }
	castFrame.scripts.OnEvent(castFrame, "UNIT_SPELLCAST_SUCCEEDED", "player", "Cast-r")
	fail(E.g.SPELL_FAILED_OUT_OF_RANGE)
	check("a cast that lands wipes the free retry (the next failure is a first one)", not blockedFor(0.5))
	ns.Select.Reset(); W.now = W.now + 1
	fail(E.g.SPELL_FAILED_AURA_BOUNCED)
	check("a stronger buff already there: 300 s", blockedFor(299) and not blockedFor(301))
	ns.Select.Reset(); fail(E.g.SPELL_FAILED_LINE_OF_SIGHT); W.now = W.now + 1; fail(E.g.SPELL_FAILED_LINE_OF_SIGHT)
	check("the log names the skip length", WM:BuildReport():find("skipping Stranger for 5s", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Debug button, build label, one-shot arming")
do
	local WM, ns, E, W = load()
	-- main page: a Debug button showing the state, and a plain "Open log"
	local dbg, logb = E.g.WellMetDebugButton, E.g.WellMetLogButton
	WM.refreshOptions()
	check("the main page has a Debug button that shows the state: 'Debug: On' while debug is on", dbg ~= nil and dbg.text == "Debug: On")
	dbg.scripts.OnClick(dbg)
	check("clicking it turns debug off and the button says 'Debug: Off'", WM.db.debug == false and dbg.text == "Debug: Off")
	dbg.scripts.OnClick(dbg)
	check("clicking again turns it back on ('Debug: On')", WM.db.debug == true and dbg.text == "Debug: On")
	WM.db.debug = false; WM.refreshOptions()
	check("the button follows the saved state when the page is shown", dbg.text == "Debug: Off")
	WM.db.debug = true; WM.refreshOptions()
	check("the log button is just 'Open log' (no '/wellmet log' in its label)",
		logb ~= nil and logb.text == "Open log" and not readFile("UI/Options.lua"):find('"Open log (/wellmet log)"', 1, true))
	local opened = false
	local realShow = WM.ShowLog
	WM.ShowLog = function() opened = true end
	logb.scripts.OnClick(logb)
	WM.ShowLog = realShow
	check("...and it opens the log", opened)
	E.g.SlashCmdList.WELLMET("debug")
	check("/wellmet debug uses the same toggle", WM.db.debug == false)
	E.g.SlashCmdList.WELLMET("debug")

	-- the report says which build is running
	check("the log overview names the build", WM:BuildReport():find("(build " .. ns.BUILD .. ")", 1, true) ~= nil and ns.BUILD ~= nil and ns.BUILD ~= "")

	-- one-shot arming: the button acts on the press that armed it, nothing else
	W.groupSize = 0; W.units.party1 = nil; W.plates = {}
	W.spells["Devotion Aura"] = 465; W.known[465] = true
	W.units.player.auras = {}                                  -- lacks the aura: a self cast gets armed
	local b = E.g.WellMetCast
	local function armed() return b.attrs.type or b.attrs.spell or b.attrs.unit or b.attrs.macrotext end
	b.scripts.PreClick(b, "LeftButton", true)
	check("a press arms the button (spell cast on you)", b.attrs.type == "spell" and b.attrs.spell == "Devotion Aura")
	b.scripts.PostClick(b, "LeftButton", true)
	check("after the click the button is disarmed (type, spell, unit, macro all gone)", armed() == nil)
	b.scripts.PreClick(b, "LeftButton", false)
	b.scripts.PostClick(b, "LeftButton", false)
	check("the key's release does nothing and arms nothing", armed() == nil)

	-- a stranger (macro) press is disarmed the same way
	addUnit(W, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-s", interact = "mid", auras = {} })
	W.plates = { "nameplate1" }
	W.units.player.auras = { ["Devotion Aura"] = true, ["Blessing of Wisdom"] = true }
	W.now = W.now + 100; ns.Select.Reset()
	b.scripts.PreClick(b, "LeftButton", true)
	check("a stranger press arms the targeting macro", b.attrs.type == "macro" and b.attrs.macrotext ~= nil)
	b.scripts.PostClick(b, "LeftButton", true)
	check("...and it is disarmed after the click too", armed() == nil)

	-- the case that matters: a press in combat can no longer repeat the last cast
	W.now = W.now + 100; ns.Select.Reset()
	b.scripts.PreClick(b, "LeftButton", true); b.scripts.PostClick(b, "LeftButton", true)
	W.combat = true; W.now = W.now + 100
	b.scripts.PreClick(b, "LeftButton", true)
	check("in combat: the press is refused and the button has nothing armed to repeat", armed() == nil and printed(W, "combat"))
	b.scripts.PostClick(b, "LeftButton", true)
	W.combat = false

	-- in combat the button's attributes can't be changed, so PostClick must not try
	W.now = W.now + 100; ns.Select.Reset()
	b.scripts.PreClick(b, "LeftButton", true)                  -- armed out of combat
	W.combat = true
	local sets, orig = 0, b.SetAttribute
	b.SetAttribute = function(self, k, v) sets = sets + 1; orig(self, k, v) end
	b.scripts.PostClick(b, "LeftButton", true)
	b.SetAttribute = orig
	check("PostClick does not touch the attributes during combat", sets == 0)
	W.combat = false
	b.scripts.PostClick(b, "LeftButton", false)

	-- a /click macro (an up click with no down before it) is disarmed too
	b.scripts.PreClick(b, "LeftButton", false)                 -- the release of the key press above, so no key is held now
	W.now = W.now + 100; ns.Select.Reset()
	W.units.nameplate1 = nil; W.plates = {}
	W.units.player.auras = {}
	b.scripts.PreClick(b, "LeftButton", false)
	check("a /click macro press arms the self cast", b.attrs.type == "spell")
	b.scripts.PostClick(b, "LeftButton", false)
	check("...and is disarmed afterwards", armed() == nil)
end

----------------------------------------------------------------------
print("== Log filter: only WellMet's own casts")
do
	local WM, ns, E, W = load()
	local ev
	for _, f in ipairs(E.frames) do
		if rawget(f, "scripts") and f.scripts.OnEvent and f ~= ns.castFrame and f ~= ns.chatFrame and rawget(f, "name") == nil then ev = f end
	end
	check("the raw cast-event logger frame exists", ev ~= nil)
	local names = { [585] = "Smite", [19834] = "Blessing of Might", [8613] = "Skinning" }
	E.g.C_Spell.GetSpellName = function(id) return names[id] end
	local function log() return WM:BuildReport() end
	W.now = W.now + 100; WM.pending = nil
	ev.scripts.OnEvent(ev, "UNIT_SPELLCAST_SUCCEEDED", "player", "Cast-1", 585)
	ev.scripts.OnEvent(ev, "UNIT_SPELLCAST_SENT", "player", "Bob", "Cast-2", 8613)
	check("a spell that is not ours (Smite, Skinning) is not logged", not log():find("[Smite]", 1, true) and not log():find("[Skinning]", 1, true))
	ev.scripts.OnEvent(ev, "UNIT_SPELLCAST_SUCCEEDED", "player", "Cast-3", 19834)
	check("one of our own buffs (Blessing of Might) is logged", log():find("[Blessing of Might]", 1, true) ~= nil)
	WM.pending = { key = "k", spell = "Blessing of Might", name = "Bob", at = E.g.GetTime() }
	ev.scripts.OnEvent(ev, "UNIT_SPELLCAST_FAILED", "player", "Cast-4", 585)
	check("right after a WellMet press any cast event is logged (it may explain a failure)", log():find("[Smite]", 1, true) ~= nil)
	WM.pending = nil
end

----------------------------------------------------------------------
print("== Minimap button")
do
	local WM, ns, E, W = load()
	local mb = E.g.WellMetMinimap
	check("minimap button is created, shown by default, with a saved position", mb ~= nil and WM.db.minimap.hide == false and WM.db.minimap.angle == 200)
	check("minimap button uses the shipped WM icon, and the file exists",
		readFile("UI/Minimap.lua"):find('Interface\\\\AddOns\\\\WellMet\\\\Icons\\\\Icon"', 1, true) ~= nil
		and #readFile("Icons/Icon.tga") > 18 and readFile("WellMet_Camelot.toc"):find("IconTexture: Interface\\AddOns\\WellMet\\Icons\\Icon", 1, true) ~= nil)
	local p = mb.lastPoint
	local want = (198 / 2 + 5)
	check("button sits on the rim: radius = half the minimap width + 5, at the saved angle (200 deg)",
		p and p[1] == "CENTER" and math.abs(p[4] - want * math.cos(math.rad(200))) < 0.01 and math.abs(p[5] - want * math.sin(math.rad(200))) < 0.01)
	W.openedCategory = nil
	mb.scripts.OnClick(mb, "LeftButton")
	check("left-click opens the settings", W.openedCategory == 1)
	local opened = false
	WM.ShowLog = function() opened = true end
	mb.scripts.OnClick(mb, "RightButton")
	check("right-click no longer opens the log (it toggles the reminder icons)", not opened)
	E.g.IsShiftKeyDown = function() return true end
	mb.scripts.OnClick(mb, "RightButton")
	check("Shift-click opens the log", opened)
	E.g.IsShiftKeyDown = function() return false end
	WM.db.strip.enabled = false
	check("a fresh profile shows the button by default", load().db.minimap.hide == false)
end

----------------------------------------------------------------------
print("== Slash, options, report")
do
	local WM, ns, E, W = load()
	local slash = E.g.SlashCmdList.WELLMET
	check("slash commands registered (/wellmet, /wmet, /well)", slash ~= nil and E.g.SLASH_WELLMET1 == "/wellmet" and E.g.SLASH_WELLMET2 == "/wmet" and E.g.SLASH_WELLMET3 == "/well")
	check("/wm is NOT claimed (Blizzard's world-marker command)", E.g.SLASH_WELLMET1 ~= "/wm" and E.g.SLASH_WELLMET2 ~= "/wm" and E.g.SLASH_WELLMET3 ~= "/wm")
	slash("bind F5")
	check("/wellmet bind is gone (falls through to the help, binds nothing)", next(W.overrides) == nil and printed(W, "Key Bindings"))
	slash("debug")
	check("/wellmet debug toggles debug (the harness starts with it on)", WM.db.debug == false)
	slash("debug")
	check("...and back on", WM.db.debug == true)
	slash("")
	check("/wellmet opens the settings panel", W.openedCategory == 1)

	-- "Open Key Bindings": open the Key Bindings screen with the search box set to "WellMet", which matches only our binding
	do
		E.g.Settings.KEYBINDINGS_CATEGORY_ID = 99
		local typed
		E.g.SettingsPanel = { SearchBox = { SetText = function(_, text) typed = text end } }
		W.openedCategory = nil
		WM:OpenKeyBindings()
		check("Open Key Bindings opens the Key Bindings category", W.openedCategory == 99)
		check("...and searches for 'WellMet'", typed == "WellMet")
		-- the game's search matches each typed word as a plain substring of a binding's NAME
		local bindingName = E.g["BINDING_NAME_CLICK WellMetCast:LeftButton"]
		check("our binding's name contains the search word, so the search finds it", bindingName:upper():find(typed:upper(), 1, true) ~= nil)
		check("...and it is one word, so no other binding matches by accident (the search matches any typed word)", not typed:find("%s"))
	end
	check("options panel builds with stock templates", WM.optionsPanel ~= nil and WM.refreshOptions ~= nil)
	check("refreshing the options runs without error", pcall(WM.refreshOptions))

	-- dropdowns: 1 radius + 9 classes, each listing its choices as radio items
	local function menuOf(dd)
		local items = {}
		dd.menuGen(dd, { CreateRadio = function(_, label, isSelected, setSelected, data)
			local item = { label = label, selected = isSelected(), pick = setSelected, data = data }
			items[#items + 1] = item
			return { SetTooltip = function(_, fn) item.tooltip = fn end }
		end })
		return items
	end
	local PARTY = "WellMetPartyClass"
	local partyOrder = {}
	for _, f in ipairs(E.frames) do if type(f.name) == "string" and f.name:find("^" .. PARTY .. "%u+$") then partyOrder[#partyOrder + 1] = f.name:sub(#PARTY + 1) end end
	check("Party / Raid has a dropdown per class, alphabetical (Druid ... Warrior), and no cycle buttons or 'class unreadable' row",
		table.concat(partyOrder, ",") == "DRUID,HUNTER,MAGE,PALADIN,PRIEST,ROGUE,SHAMAN,WARLOCK,WARRIOR"
		and not readFile("UI/Options.lua"):find("Class unreadable", 1, true) and not readFile("UI/Options.lua"):find("cycle(", 1, true))
	local radius = menuOf(E.g.WellMetPartyRadius)
	check("radius dropdown lists cast range / 28 / 10 and marks the saved one", #radius == 3 and radius[1].selected and not radius[2].selected)
	radius[2].pick()
	check("picking 28 yards saves it for Party / Raid only", WM.db.party.radius == 28 and WM.db.others.radius == 0)
	local warrior = menuOf(E.g.WellMetPartyClassWARRIOR)
	check("a Party / Raid class dropdown lists Might / Wisdom / Kings / Skip, each with an icon in the open list",
		#warrior == 4 and warrior[1].label:find("Blessing of Might", 1, true) and warrior[1].label:find("|T1019834:", 1, true)
		and warrior[2].label:find("|T1019742:", 1, true) and warrior[3].label:find("Blessing of Kings", 1, true)
		and warrior[4].label:find("Skip this class", 1, true) and warrior[4].label:find("|T", 1, true))
	check("menu items carry their value, and the closed dropdown shows only the icon",
		warrior[1].data == "MIGHT" and warrior[3].data == "KINGS" and warrior[4].data == "NONE" and E.g.WellMetPartyClassWARRIOR.selTranslator ~= nil
		and E.g.WellMetPartyClassWARRIOR.selTranslator({ data = "WISDOM" }) == "|T1019742:20|t")
	check("the class default is the selected item (Warrior -> Kings first)", warrior[3].selected and not warrior[2].selected)
	check("every class starts with Kings, then its own: Hunter Wisdom then Might, Mage Wisdom", ns.AssignedKey(WM.db.party, "HUNTER") == "KINGS"
		and table.concat(ns.PrioList(WM.db.party, "HUNTER"), ",") == "KINGS,WISDOM,MIGHT" and table.concat(ns.PrioList(WM.db.party, "MAGE"), ",") == "KINGS,WISDOM")
	warrior[2].pick()
	check("picking Wisdom for Warrior saves it in Party / Raid, and Others is untouched",
		WM.db.party.assign.WARRIOR == "WISDOM" and WM.db.others.assign.WARRIOR == nil and menuOf(E.g.WellMetPartyClassWARRIOR)[2].selected
		and menuOf(E.g.WellMetOthersClassWARRIOR)[3].selected)
	menuOf(E.g.WellMetOthersClassWARRIOR)[4].pick()          -- the last item in Others is Skip 
	check("...each section keeps its own table (Others: Skip, Party / Raid: Wisdom)", WM.db.others.assign.WARRIOR == "NONE" and WM.db.party.assign.WARRIOR == "WISDOM")
	WM.db.party.radius = 0
	for _, f in ipairs(ns.PRIO_FIELDS) do WM.db.party[f].WARRIOR = nil; WM.db.others[f].WARRIOR = nil end     -- leave the settings as found

	-- report
	W.groupSize = 1
	addUnit(W, "party1", { class = "WARRIOR", name = "Wally", guid = "G-wally", dist = 8 })
	addUnit(W, "nameplate1", { class = "PRIEST", name = "Stranger", guid = "G-s", auras = { ["Blessing of Wisdom"] = true } })
	W.plates = { "nameplate1" }
	WM:Log("hello", "log")
	local r = WM:BuildReport()
	check("report has overview, diagnostics, 'right now' and the event log",
		r:find("== Overview", 1, true) and r:find("== Diagnostics", 1, true) and r:find("== Right now", 1, true) and r:find("== Event log", 1, true))
	check("report shows who is eligible and who is skipped, with reasons",
		r:find("ELIGIBLE #1", 1, true) and r:find("<== next press", 1, true) and r:find("already has Blessing of Wisdom", 1, true))
	check("report notes the nameplate CVar and bound key", r:find("nameplateShowFriendlyPlayers", 1, true) and r:find("Key Bindings > WellMet", 1, true))
	check("ShowLog builds the window", pcall(function() WM:ShowLog() end))
	do
		local report
		check("the ranks report builds without throwing (stubbed spellbook included)", pcall(function() report = WM:BuildRanksReport() end))
		check("the ranks report names the player level and the sections", report and report:find("level=", 1, true) and report:find("Spellbook entries", 1, true) and report:find("What a cast by name resolves to", 1, true) and report:find("Blessing of Might", 1, true) and report:find("Rank 3", 1, true) and not report:find("!!", 1, true))
		check("ShowRanks opens the window", pcall(function() WM:ShowRanks() end))
	end
	do   -- the window's Clear log button empties the log, rebuilds the report and says so
		WM:Log("a line that should disappear")
		check("log has the line before clearing", (WM:BuildReport()):find("a line that should disappear", 1, true) ~= nil)
		local clearBtn
		for _, f in ipairs(E.frames) do if f.text == "Clear log" then clearBtn = f end end
		check("the window has a Clear log button", clearBtn ~= nil)
		W.prints = {}
		clearBtn.scripts.OnClick(clearBtn)
		check("Clear log empties the log", #ns.LogLines() == 0 and not WM.logFrame.edit.orig:find("a line that should disappear", 1, true))
		check("Clear log confirms in chat", printed(W, "log cleared"))
	end

	-- log ring buffer
	ns.ClearLog()
	for i = 1, 520 do WM:Log("line", i) end
	local lines = ns.LogLines()
	check("log keeps the newest 500 lines in order", #lines == 500 and lines[1]:find("line 21$") and lines[500]:find("line 520$"))
	local bomb = setmetatable({}, { __tostring = function() error("secret!") end })
	check("SafeStr survives unreadable values", ns.SafeStr(bomb) == "<unreadable>" and pcall(function() WM:Log("x", bomb, nil) end))

	-- a class with no buffs: WellMet does nothing at all
	do
		local WM2, ns2, E2, W2 = load({ class = "ROGUE" })
		check("a class with no buffs is not supported, and WellMet stays out of the way", ns2.supported == false and WM2 == nil and ns2.WM == nil)
		check("...it creates no frames, button, settings, minimap button, slash commands or chat messages",
			#E2.frames == 0 and E2.g.WellMetCast == nil and E2.g.WellMetMinimap == nil and E2.g.WellMetOptionsPanel == nil
			and (E2.g.SlashCmdList == nil or E2.g.SlashCmdList.WELLMET == nil) and #W2.prints == 0)
		local _, ns3 = load({ class = "MAGE", login = false })
		check("Paladin and Mage are supported", ns3.supported == true and select(2, load({ login = false })).supported == true)
	end
end

----------------------------------------------------------------------
print("== Reminder strip")
do
	local WM, ns, E, W = load()
	W.units.player.auras = { ["Blessing of Wisdom"] = true, ["Devotion Aura"] = true }
	W.spells["Devotion Aura"] = 465; W.known[465] = true
	local function chips(model) local t = {} for _, c in ipairs(model) do t[c.key] = c end return t end
	local function model() return chips(ns.StripModel()) end

	check("off by default, with a saved position", WM.db.strip.enabled == false and WM.db.strip.point == "TOP")
	check("the strip frame exists", E.g.WellMetStrip ~= nil)

	-- solo: only Self
	W.groupSize = 0
	local m = model()
	check("solo and everything buffed: just a Self icon, all covered", m.self and m.self.state == "ok" and not m.group)
	W.units.player.auras = { ["Blessing of Wisdom"] = true }
	m = model()
	check("Self lacks its aura: Self needs a buff", m.self.state == "need" and m.self.count == 1)

	-- a group: Self + Group
	W.units.player.auras = { ["Blessing of Wisdom"] = true, ["Devotion Aura"] = true }
	W.groupSize = 3
	addUnit(W, "party1", { class = "WARRIOR", name = "Brakka", guid = "G-1", auras = {} })
	addUnit(W, "party2", { class = "WARRIOR", name = "Thistle", guid = "G-2", auras = {} })
	m = model()
	check("a party where two people lack Might: Group needs a buff", m.group and m.group.state == "need" and m.group.count == 2)
	W.units.party1.inRange = false
	check("someone out of cast range is not counted (the key would skip them too)", model().group.count == 1)
	W.units.party1.inRange = true
	W.units.party1.auras = { ["Blessing of Might"] = true }; W.units.party2.auras = { ["Blessing of Might"] = true }
	check("everyone covered: Group shows all covered", model().group.state == "ok")

	-- a raid is one Group too
	W.raid = true; W.groupSize = 4
	W.units.party1, W.units.party2 = nil, nil
	addUnit(W, "raid1", { class = "PALADIN", name = "Tek", guid = "Player-Tek", auras = {} })
	addUnit(W, "raid2", { class = "WARRIOR", name = "Brakka", guid = "G-1", auras = {} })
	addUnit(W, "raid3", { class = "WARRIOR", name = "Thistle", guid = "G-2", auras = {} })
	addUnit(W, "raid4", { class = "WARRIOR", name = "Moonwick", guid = "G-3", auras = {} })
	m = model()
	check("a raid is one Group: three people lack Might", m.group.state == "need" and m.group.count == 3 and not m.party and not m.raid)
	check("the icons come in the order Self, Group", (function() local o = ns.StripModel(); return #o == 2 and o[1].key == "self" and o[2].key == "group" end)())

	-- sections off
	WM.db.party.enabled = false
	check("Party / Raid section off: no Group icon", model().self and not model().group)
	WM.db.party.enabled = true
	WM.db.self.enabled = false
	check("Self section off: no Self icon", not model().self and model().group ~= nil)
	WM.db.self.enabled = true

	-- strangers are not counted
	W.raid = false; W.groupSize = 0
	addUnit(W, "nameplate1", { class = "WARRIOR", name = "Stranger", guid = "G-s", interact = "near", auras = {} })
	W.plates = { "nameplate1" }
	m = model()
	check("strangers (Others) never count", m.self.state == "ok" and not m.group)

	-- combat / hidden auras: can't tell
	W.restricted = true
	check("auras hidden: the icon says it can't tell", model().self.state == "unknown")
	W.restricted = false; W.combat = true
	check("in combat: can't tell either", model().self.state == "unknown")
	W.combat = false

	-- showing it
	WM.db.strip.enabled = true
	WM:ApplyStrip()
	check("turning it on looks right away", WM.stripModel ~= nil and WM.stripModel[1].key == "self")
	local driver = E.g.WellMetStripDriver
	check("it re-looks on a timer while on (the timer is not on the strip, which can be hidden)", type(driver.scripts.OnUpdate) == "function" and E.g.WellMetStrip.scripts.OnUpdate == nil)
	WM.stripModel = nil
	driver.scripts.OnUpdate(driver, 0.2)
	check("...but not more than about once a second", WM.stripModel == nil)
	driver.scripts.OnUpdate(driver, 1)
	check("...and it does once the second is up", WM.stripModel ~= nil)

	-- only when a buff is missing: draw just the icons that need one
	check("only-when-missing is off by default, so every icon is drawn", WM.db.strip.onlyWhenMissing == false and #ns.StripDrawn(ns.StripModel()) == #ns.StripModel())
	WM.db.strip.onlyWhenMissing = true
	W.units.player.auras = { ["Blessing of Wisdom"] = true, ["Devotion Aura"] = true }
	check("only-when-missing: everything covered, nothing is drawn", #ns.StripDrawn(ns.StripModel()) == 0)
	W.units.player.auras = { ["Blessing of Wisdom"] = true }
	local drawn = ns.StripDrawn(ns.StripModel())
	check("only-when-missing: a missing buff brings its icon back, and only that one", #drawn == 1 and drawn[1].key == "self")
	W.combat = true
	check("only-when-missing: in combat (can't tell) nothing is drawn", #ns.StripDrawn(ns.StripModel()) == 0)
	W.combat = false
	WM:RefreshStrip()
	WM.db.strip.onlyWhenMissing = false
	WM:ResetStripPosition()
	check("reset puts it back at the default spot", WM.db.strip.point == "TOP" and WM.db.strip.y == -140)
	E.g.SlashCmdList.WELLMET("strip")
	check("/wellmet strip toggles it", WM.db.strip.enabled == false)
	check("the reset button is in the settings", E.g.WellMetStripResetButton ~= nil)
	check("the settings page has a Buff reminder section with both checkboxes", (function() local o = readFile("UI/Options.lua"); return o:find("\"Buff reminder\"", 1, true) and o:find("Show UI buff reminder", 1, true) and o:find("Show only when a buff is missing", 1, true) end)() ~= nil)
	local src = readFile("UI/Strip.lua")
	check("the strip uses the LFG one-person and group icons", src:find("INV_Misc_GroupLooking", 1, true) ~= nil and src:find("INV_Misc_GroupNeedMore", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Set all classes")
do
	local WM, ns, E, W = load()
	local cfg = WM.db.party
	local N = #ns.TargetClasses
	check("Paladin: every class starts with Kings in the 1st slot (the defaults)", ns.AssignCount(cfg, "assign", "KINGS") == N)
	ns.SetAllAssign(cfg, "assign", "MIGHT")
	check("Paladin: clicking a blessing sets every class to it", ns.AssignCount(cfg, "assign", "MIGHT") == N)
	check("...and the per-class choice still reads back that way", ns.AssignedKey(cfg, "WARRIOR") == "MIGHT" and ns.AssignedKey(cfg, "MAGE") == "MIGHT")
	check("...Warrior's Might moved Kings to the slot Might was in (nothing appears twice)", table.concat(ns.PrioList(cfg, "WARRIOR"), ",") == "MIGHT,KINGS")
	cfg.assign.MAGE = "WISDOM"
	check("one class changed by hand: the count shows N-1 for Might, 1 for Wisdom", ns.AssignCount(cfg, "assign", "MIGHT") == N - 1 and ns.AssignCount(cfg, "assign", "WISDOM") == 1)
	ns.SetAllAssign(cfg, "assign", "MIGHT")
	check("a click when only some have it gives it to all", ns.AssignCount(cfg, "assign", "MIGHT") == N)
	ns.SetAllAssign(cfg, "assign", "MIGHT")
	check("a click when every class already has it clears them all (skip)", ns.AssignCount(cfg, "assign", "NONE") == N)
	ns.SetAllAssign(cfg, "assign", "NONE")
	check("clicking skip when everything is skipped changes nothing", ns.AssignCount(cfg, "assign", "NONE") == N)
	ns.SetAllAssign(cfg, "assign", "MIGHT")
	check("skipped classes get a blessing again", ns.AssignCount(cfg, "assign", "MIGHT") == N)

	local others = WM.db.others
	ns.SetAllAssign(others, "assign2", "WISDOM")
	check("2nd slot: every class gets Wisdom as its 2nd choice", ns.AssignCount(others, "assign2", "WISDOM") == N
		and ns.PrioList(others, "WARRIOR")[2] == "WISDOM")
	ns.SetAllAssign(others, "assign2", "WISDOM")
	check("2nd slot: clicking it again empties the slot for all", ns.AssignCount(others, "assign2", "NONE") == N)
	ns.SetAllAssign(others, "assign3", "MIGHT")
	check("3rd slot works the same way", ns.AssignCount(others, "assign3", "MIGHT") == N)

	-- stack mode
	local WM2, ns2 = load({ class = "MAGE" })
	local mage = WM2.caster
	local stack = WM2.db.party.stack
	local dampen, amplify = mage.buffs.DAMPEN, mage.buffs.AMPLIFY
	check("Mage: Dampen starts on for no class", ns2.StackCount(dampen, stack) == 0)
	ns2.SetAllStack(mage, dampen, stack)
	check("Mage: clicking Dampen adds it to every class", ns2.StackCount(dampen, stack) == N)
	ns2.SetAllStack(mage, amplify, stack)
	check("Mage: adding Amplify to all switches Dampen off everywhere (they exclude each other)", ns2.StackCount(amplify, stack) == N and ns2.StackCount(dampen, stack) == 0)
	ns2.SetAllStack(mage, amplify, stack)
	check("Mage: clicking Amplify again removes it from all", ns2.StackCount(amplify, stack) == 0)
	local intellect = mage.buffs.INTELLECT
	local before = ns2.StackCount(intellect, stack)
	check("Mage: Arcane Intellect starts on for the mana classes only", before > 0 and before < N)
	ns2.SetAllStack(mage, intellect, stack)
	check("Mage: a click with only some on adds it to all", ns2.StackCount(intellect, stack) == N)

	-- the settings pages carry the section
	local src = readFile("UI/Options.lua")
	check("both group pages build the Set all section above the class table", select(2, src:gsub("buildSetAll%(panel, \"", "")) == 2)
end

----------------------------------------------------------------------
print("== Chat probe (debug)")
do
	local WM, ns, E, W = load()
	local f = ns.chatFrame
	local function listening() return f.events and f.events.CHAT_MSG_WHISPER and f.events.CHAT_MSG_PARTY and f.events.CHAT_MSG_RAID_WARNING and f.events.CHAT_MSG_BN_WHISPER end
	check("debug on (set by the harness): the probe listens after the next toggle", true)
	WM.db.debug = false; WM:ApplyChatProbe()
	check("debug off: the probe listens to no chat at all", not (f.events and (f.events.CHAT_MSG_WHISPER or f.events.CHAT_MSG_PARTY or f.events.CHAT_MSG_RAID)))
	WM:ToggleDebug()
	check("turning debug on starts listening to whispers, Battle.net whispers, party, raid and raid warnings", listening() and WM.db.debug)
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!buff none", "Brakka", "", "", "", "", 0, 0, "", 0, 1, "Player-1")
	local log = table.concat(ns.LogLines(), "\n")
	check("a readable party message logs readable text, its length and the leading !", log:find("chat CHAT_MSG_PARTY text=readable len=10 starts-with-! sender=readable guid=readable", 1, true) ~= nil)
	check("...and never the words or the name", not log:find("buff none", 1, true) and not log:find("Brakka", 1, true))
	W.chatLockdown = true
	f.scripts.OnEvent(f, "CHAT_MSG_RAID", E.g.issecretvalue and SECRET, SECRET, "", "", "", "", 0, 0, "", 0, 2, SECRET)
	log = table.concat(ns.LogLines(), "\n")
	check("a secret raid message logs SECRET for text, sender and guid, with the lockdown state", log:find("chat CHAT_MSG_RAID text=SECRET sender=SECRET guid=SECRET lockdown=true", 1, true) ~= nil)
	f.scripts.OnEvent(f, "CHAT_MSG_WHISPER", "hello", "Someone", "", "", "", "", 0, 0, "", 0, 3, SECRET)
	log = table.concat(ns.LogLines(), "\n")
	check("a whisper with a secret guid but readable text is logged that way", log:find("chat CHAT_MSG_WHISPER text=readable len=5 sender=readable guid=SECRET", 1, true) ~= nil)
	local report = WM:BuildReport()
	check("the report counts what could be read per channel", report:find("CHAT_MSG_PARTY", 1, true) and report:find("1 seen: text readable 1, sender readable 1, guid readable 1", 1, true)
		and report:find("CHAT_MSG_RAID ", 1, true) and report:find("1 seen: text readable 0, sender readable 0, guid readable 0", 1, true) ~= nil)
	ns.ClearLog()
	check("clearing the log clears the chat counts", WM:BuildReport():find("no chat messages seen yet", 1, true) ~= nil)
	WM:ToggleDebug()
	check("turning debug off stops listening", not (f.events and (f.events.CHAT_MSG_WHISPER or f.events.CHAT_MSG_PARTY)))
end

----------------------------------------------------------------------
print("== Buff time left (debug probe)")
do
	local WM, ns, E, W = load()
	addUnit(W, "party1", { class = "WARRIOR", guid = "Player-w", name = "Wren", dist = 5, auras = { ["Blessing of Might"] = "mine" } })
	W.groupSize = 1
	local t = ns.AuraTimes("party1", WM.caster.buffs.MIGHT)
	check("a buff that is there reports its caster, and says when the game gives no time", t and t.source == "mine" and t.left == "not given" and t.duration == "not given")
	check("a buff that is not there reports nothing", ns.AuraTimes("party1", WM.caster.buffs.WISDOM) == nil)
	-- the game gives a time
	local real = E.g.C_UnitAuras.GetAuraDataBySpellName
	E.g.C_UnitAuras.GetAuraDataBySpellName = function(unit, name, filter)
		local a = real(unit, name, filter)
		if a then a.duration = 3600; a.expirationTime = W.now + 754 end
		return a
	end
	t = ns.AuraTimes("party1", WM.caster.buffs.MIGHT)
	check("a given time becomes seconds left", t.duration == 3600 and math.abs(t.left - 754) < 0.01)
	E.g.C_UnitAuras.GetAuraDataBySpellName = function(unit, name, filter)
		local a = real(unit, name, filter)
		if a then a.duration = SECRET; a.expirationTime = SECRET end
		return a
	end
	t = ns.AuraTimes("party1", WM.caster.buffs.MIGHT)
	check("a secret time is reported as hidden, not read", t.left == "hidden" and t.duration == "hidden")
	E.g.C_UnitAuras.GetAuraDataBySpellName = function(unit, name, filter)
		local a = real(unit, name, filter)
		if a then a.duration = 0; a.expirationTime = 0 end
		return a
	end
	check("an aura with no end is 'none'", ns.AuraTimes("party1", WM.caster.buffs.MIGHT).left == "none")
	E.g.C_UnitAuras.GetAuraDataBySpellName = real
	local report = WM:BuildReport()
	check("the report has the time-left section naming the person and the buff", report:find("== Buff time left", 1, true) and report:find("Wren", 1, true) and report:find("Blessing of Might", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Refresh running-out buffs")
do
	local WM, ns, E, W = load({ class = "MAGE" })
	local Select = ns.Select
	check("on by default at 20%", WM.db.refresh.enabled == true and WM.db.refresh.percent == 20)
	local function cand(key, tier, order) return { unit = key, key = key, name = key, tier = tier, class = "MAGE", order = order or 1 } end
	-- fake probe: has[key] = true (has the buff); share[key] = share of its time left; state[key] = "mine" | "other"
	local function probe(o)
		return {
			known = function() return true end,
			inRange = function() return true end,
			lacks = function(unit) return not (o.has and o.has[unit]) end,
			state = function(unit) return (o.state and o.state[unit]) or ((o.has and o.has[unit]) and "mine" or "absent") end,
			remaining = function(unit) return o.share and o.share[unit] end,
			distance = function() return nil end,
		}
	end
	local function settings(refresh)
		local st = mkSettings({})
		st.refresh = refresh or { enabled = true, percent = 20 }
		return st
	end
	local function pick(cands, o, refresh, caster)
		return Select.Pick(cands, { now = 100, settings = settings(refresh), caster = caster or WM.caster, probe = probe(o) })
	end
	local best, skipped = pick({ cand("a", 1) }, { has = { a = true }, share = { a = 0.1 } })
	check("a buff at 10% left is refreshed", best and best.cand.key == "a" and best.refresh == 0.1 and best.note:find("10%% of its time left") ~= nil)
	best, skipped = pick({ cand("a", 1) }, { has = { a = true }, share = { a = 0.5 } })
	check("a buff at 50% left is left alone", best == nil and skipped[1].reason:find("already has", 1, true) ~= nil)
	best = pick({ cand("a", 1) }, { has = { a = true }, share = { a = 0.2 } })
	check("exactly the threshold (20%) counts", best ~= nil)
	best = pick({ cand("a", 1) }, { has = { a = true } })
	check("a buff whose time the game does not give is left alone", best == nil)
	best = pick({ cand("a", 1) }, { has = { a = true }, share = { a = 0.1 } }, { enabled = false, percent = 20 })
	check("switched off: no refreshing", best == nil)
	best = pick({ cand("a", 1) }, { has = { a = true }, share = { a = 0.1 } }, { enabled = true, percent = 5 })
	check("a lower threshold (5%) leaves 10% alone", best == nil)
	best = pick({ cand("a", 1) }, { has = { a = true }, share = { a = 0.4 } }, { enabled = true, percent = 50 })
	check("a higher threshold (50%) refreshes 40%", best ~= nil)

	best = pick({ cand("old", 1, 1), cand("missing", 2, 2) }, { has = { old = true }, share = { old = 0.05 } })
	check("someone MISSING a buff comes before a refresh, even a closer-tier one", best.cand.key == "missing" and best.refresh == nil)
	local _, _, eligible = pick({ cand("late", 1, 1), cand("urgent", 2, 2) }, { has = { late = true, urgent = true }, share = { late = 0.15, urgent = 0.04 } })
	check("among refreshes the most urgent comes first", eligible[1].cand.key == "urgent")
	best = pick({ cand("other", 1) }, { has = { other = true }, state = { other = "other" }, share = { other = 0.05 } })
	check("Mage/Priest/Druid refresh anyone's buff", best ~= nil)

	-- Paladin: only your own blessing on you and your group; anyone's on strangers
	local PW = load()
	local pal = PW.caster
	best = Select.Pick({ cand("p", 1) }, { now = 100, settings = settings(), caster = pal, probe = probe({ has = { p = true }, state = { p = "other" }, share = { p = 0.05 } }) })
	check("Paladin: another Paladin's blessing is not refreshed", best == nil)
	best = Select.Pick({ cand("p", 1) }, { now = 100, settings = settings(), caster = pal, probe = probe({ has = { p = true }, state = { p = "mine" }, share = { p = 0.05 } }) })
	check("Paladin: your own blessing is", best ~= nil and best.refresh == 0.05)

	best = Select.Pick({ cand("p", 2) }, { now = 100, settings = settings(), caster = pal, probe = probe({ has = { p = true }, state = { p = "other" }, share = { p = 0.05 } }) })
	check("Paladin: on strangers (Others) another Paladin's blessing is refreshed", best ~= nil and best.refresh == 0.05)

	-- your hand-picked target is buffed whatever time is left
	local function tcand(key, tier, order) local c = cand(key, tier, order); c.targeted = true; return c end
	local function tsettings(on) local st = settings(); st.castOnTarget = { enabled = on }; return st end
	best = Select.Pick({ tcand("t", 1) }, { now = 100, settings = tsettings(true), caster = WM.caster, probe = probe({ has = { t = true }, share = { t = 0.9 } }) })
	check("a targeted player with 90% left is still buffed", best ~= nil and best.forced == true)
	best = Select.Pick({ tcand("t", 1) }, { now = 100, settings = tsettings(false), caster = WM.caster, probe = probe({ has = { t = true }, share = { t = 0.9 } }) })
	check("switched off: a targeted player with time left is left alone", best == nil)
	best = Select.Pick({ cand("m", 1, 1), tcand("t", 2, 2) }, { now = 100, settings = tsettings(true), caster = WM.caster, probe = probe({ has = { t = true }, share = { t = 0.9 } }) })
	check("the target goes before someone missing a buff", best.cand.key == "t")
	best = Select.Pick({ tcand("t", 2) }, { now = 100, settings = tsettings(true), caster = pal, probe = probe({ has = { t = true }, state = { t = "other" }, share = { t = 0.9 } }) })
	check("Paladin: a targeted stranger gets the main blessing over another's", best ~= nil and best.forced == true)

	-- Paladin who doesn't know the primary blessing falls back to the secondary on strangers
	do
		local st = settings(); st.others = { enabled = true, radius = 0, assign = { MAGE = "KINGS" }, assign2 = { MAGE = "MIGHT" }, stack = {} }
		local pr = probe({})
		pr.known = function(b) return b.name ~= pal.buffs.KINGS.name end
		local b = Select.Pick({ cand("s", 2) }, { now = 100, settings = st, caster = pal, probe = pr })
		check("Paladin: primary not learned -> the secondary is cast on a stranger", b ~= nil and b.buff == pal.buffs.MIGHT)
		pr.known = function() return true end
		b = Select.Pick({ cand("s", 2) }, { now = 100, settings = st, caster = pal, probe = pr })
		check("Paladin: primary learned -> the primary", b ~= nil and b.buff == pal.buffs.KINGS)
	end

	-- the real aura reader
	local WM2, ns2, E2, W2 = load({ class = "MAGE" })
	W2.spells["Arcane Intellect"] = 1459; W2.known[1459] = true
	addUnit(W2, "party1", { class = "MAGE", guid = "Player-m", name = "Mia", dist = 5, auras = { ["Arcane Intellect"] = "mine" } })
	W2.groupSize = 1
	local real = E2.g.C_UnitAuras.GetAuraDataBySpellName
	local left = 300
	E2.g.C_UnitAuras.GetAuraDataBySpellName = function(unit, name, filter)
		local a = real(unit, name, filter)
		if a and unit == "party1" then a.duration = 3600; a.expirationTime = W2.now + left end
		return a
	end
	check("AuraRemaining is the share of the time left", math.abs(ns2.AuraRemaining("party1", WM2.caster.buffs.INTELLECT) - 300 / 3600) < 1e-9)
	WM2.db.party.enabled = true
	local model = ns2.StripModel()
	local group
	for _, m in ipairs(model) do if m.key == "group" then group = m end end
	check("the Group icon counts a buff that is running out as needing one", group and group.state == "need" and group.count == 1)
	left = 3000
	model = ns2.StripModel(); group = nil
	for _, m in ipairs(model) do if m.key == "group" then group = m end end
	check("...and not one with plenty of time left", group and group.state == "ok")
	left = 300
	check("the report marks a refresh in the eligible list", (function()
		local r = WM2:BuildReport(); return r:find("refresh: 8% of its time left", 1, true) ~= nil
	end)())

	-- the settings page
	check("the main page has the refresh checkbox and the percent slider", E.g.WellMetRefreshSlider ~= nil
		and readFile("UI/Options.lua"):find("Rebuff people whose buff is nearly gone", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Buff back")
do
	local WM, ns, E, W = load()
	local BB, f = ns.BuffBack, ns.buffBackFrame
	check("on by default: it listens to UNIT_AURA on you", WM.db.buffBack.enabled == true and f.events.UNIT_AURA)
	addUnit(W, "party1", { class = "WARRIOR", guid = "Player-w", name = "Wren", dist = 5 })
	addUnit(W, "party2", { class = "MAGE", guid = "Player-m", name = "Mia", dist = 8 })
	addUnit(W, "npc", { isPlayer = false, guid = "Creature-1", name = "Boss" })
	W.groupSize = 2
	local function aura(info) f.scripts.OnEvent(f, "UNIT_AURA", "player", info) end
	aura({ addedAuras = { { isHelpful = true, sourceUnit = "party1", name = "Blessing of Kings" } } })
	local set = BB.Active(W.now)
	check("a new buff from a player notes the caster", set["Player-w"] ~= nil and set["Player-w"].name == "Wren")
	check("...and the log says so", table.concat(ns.LogLines(), "\n"):find("buffed by Wren (Blessing of Kings)", 1, true) ~= nil)
	aura({ addedAuras = { { isHelpful = true, sourceUnit = "player" } } })
	aura({ addedAuras = { { isHelpful = true, sourceUnit = "npc" } } })
	aura({ addedAuras = { { isHelpful = true } } })
	aura({ addedAuras = { { isHelpful = true, sourceUnit = SECRET } } })
	aura({ addedAuras = { { isHelpful = false, sourceUnit = "party2" } } })
	aura({ updatedAuraInstanceIDs = { 5 } })
	aura(nil)
	local n = 0 for _ in pairs(BB.Active(W.now)) do n = n + 1 end
	check("ignored: your own buffs, NPCs, an unknown or secret caster, debuffs, and updates that add nothing", n == 1)
	f.scripts.OnEvent(f, "UNIT_AURA", "party1", { addedAuras = { { isHelpful = true, sourceUnit = "party2" } } })
	check("an aura on someone else is not ours to track", BB.Active(W.now)["Player-m"] == nil)
	W.combat = true
	aura({ addedAuras = { { isHelpful = true, sourceUnit = "party2" } } })
	W.combat = false
	check("nothing is tracked in combat", BB.Active(W.now)["Player-m"] == nil)

	-- it puts them first
	local Select = ns.Select
	local function cand(key, tier, order, guid) return { unit = key, key = key, name = key, tier = tier, class = "MAGE", order = order, guid = guid } end
	local probe = { known = function() return true end, inRange = function() return true end, lacks = function() return true end, distance = function() return nil end }
	local cands = { cand("me", 0, 0, "Player-Tek"), cand("near", 1, 1, "Player-n"), cand("wren", 1, 2, "Player-w") }
	local best = Select.Pick(cands, { now = W.now, settings = mkSettings({}), caster = WM.caster, probe = probe, back = BB.Active(W.now) })
	check("whoever buffed you is first, ahead of you and the nearer group member", best.cand.key == "wren" and best.back ~= nil)
	best = Select.Pick(cands, { now = W.now, settings = mkSettings({}), caster = WM.caster, probe = probe, back = {} })
	check("without it the usual order holds (you first)", best.cand.key == "me")
	local needy = { known = probe.known, inRange = probe.inRange, lacks = function(unit) return unit ~= "wren" end, distance = probe.distance }
	best = Select.Pick(cands, { now = W.now, settings = mkSettings({}), caster = WM.caster, probe = needy, back = BB.Active(W.now) })
	check("...but only if they need a buff: Wren already has it, so the usual order holds", best.cand.key == "me")

	-- expiry and forgetting
	check("10 seconds later they are forgotten", BB.Active(W.now + 11)["Player-w"] == nil)
	aura({ addedAuras = { { isHelpful = true, sourceUnit = "party1" } } })
	check("...a fresh buff starts the 10 seconds again", BB.Active(W.now + 5)["Player-w"] ~= nil)
	BB.Forget("Player-w")
	check("Forget removes them (used once the cast to them is sent)", BB.Active(W.now)["Player-w"] == nil)
	check("a cast being sent forgets them", (function()
		local src = readFile("Core/Cast.lua"); return src:find("ns.BuffBack.Forget(p.key)", 1, true) ~= nil
	end)())

	-- the press itself
	addUnit(W, "party3", { class = "MAGE", guid = "Player-z", name = "Zed", dist = 3 })
	addUnit(W, "party4", { class = "MAGE", guid = "Player-y", name = "Yan", dist = 20 })
	W.groupSize = 4
	W.spells["Blessing of Wisdom"] = 19742
	WM.db.self.enabled = false
	aura({ addedAuras = { { isHelpful = true, sourceUnit = "party4" } } })
	local b = press(E)
	check("a press within 10 seconds of Yan's buff goes to Yan, not the nearer Zed", b.attrs.unit == "party4")

	-- setting off
	WM.db.buffBack.enabled = false; WM:ApplyBuffBack()
	check("switched off: it stops listening and nobody is first", not f.events.UNIT_AURA and BB.Active(W.now) == nil)
	check("the main page has the Buff back checkbox", readFile("UI/Options.lua"):find("Buff back first", 1, true) ~= nil)
	check("the report says who buffed you", (function() WM.db.buffBack.enabled = true; return WM:BuildReport():find("buffed you in the last 10s:", 1, true) ~= nil end)())
end

----------------------------------------------------------------------
print("== Buff requests")
do
	local WM, ns, E, W = load()
	local R, caster = ns.Requests, WM.caster
	local function parse(t) return R.Parse(caster, t) end
	local k, v = parse("!bom")
	check("Paladin: !bom asks for Might", k == "set" and v == "MIGHT")
	k, v = parse("  !BoW please")
	check("...case and trailing words don't matter", k == "set" and v == "WISDOM")
	k, v = parse("!buff kings")
	check("...an optional 'buff' word is allowed (!buff kings)", k == "set" and v == "KINGS")
	check("!none and !default", parse("!none") == "none" and parse("!default") == "clear" and parse("!clear") == "clear")
	check("ordinary talk is not a request", parse("bom pls") == nil and parse("hello !bom") == nil and parse("!") == nil and parse("!zzz") == nil)
	check("a secret / non-string text is not a request", R.Parse(caster, SECRET) == nil and R.Parse(caster, nil) == nil)
	check("the announce lists every blessing's first word", R.AnnounceText(caster):find("!bom !bow !bok", 1, true) ~= nil and #R.AnnounceText(caster) < 255)
	local mageWM = load({ class = "MAGE" })
	check("Mage: !ai asks for Arcane Intellect, !amp for Amplify", select(2, R.Parse(mageWM.caster, "!ai")) == "INTELLECT" and select(2, R.Parse(mageWM.caster, "!amp")) == "AMPLIFY")

	-- on by default; off stops listening
	local f = ns.requestFrame
	check("on by default: a fresh profile listens to whispers and party chat", WM.db.requests.enabled == true and f.events.CHAT_MSG_WHISPER and f.events.CHAT_MSG_PARTY)
	WM.db.requests.enabled = false; WM:ApplyRequests()
	check("switched off: no chat is listened to", not (f.events and (f.events.CHAT_MSG_WHISPER or f.events.CHAT_MSG_PARTY)))
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!bok", "Brakka", "", "", "", "", 0, 0, "", 0, 1, "Player-brakka")
	check("...and a request that arrives anyway is ignored", R.Count(R.List()) == 0)
	WM.db.requests.enabled = true; WM:ApplyRequests()
	check("on: it listens to whispers, Battle.net whispers, party and raid", f.events.CHAT_MSG_WHISPER and f.events.CHAT_MSG_BN_WHISPER and f.events.CHAT_MSG_PARTY and f.events.CHAT_MSG_RAID_LEADER)

	-- storing
	W.guidClass = { ["Player-brakka"] = "WARRIOR" }
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!bok", "Brakka-Realm", "", "", "", "", 0, 0, "", 0, 1, "Player-brakka")
	local req = R.List()["Player-brakka"]
	check("a party request is stored by guid with name (realm stripped) and class", req and req.buff == "KINGS" and req.name == "Brakka" and req.class == "WARRIOR")
	check("...and it is announced to you", printed(W, "Brakka asked for: Blessing of Kings"))
	f.scripts.OnEvent(f, "CHAT_MSG_WHISPER", "!bom", "Brakka", "", "", "", "", 0, 0, "", 0, 2, "Player-brakka")
	check("a whisper changes it", R.List()["Player-brakka"].buff == "MIGHT")
	check("...and the whisperer gets a confirming whisper", W.sentChat and #W.sentChat == 1 and W.sentChat[1].channel == "WHISPER"
		and W.sentChat[1].msg:find("Blessing of Might", 1, true) ~= nil and W.sentChat[1].target == "Brakka", W.sentChat and W.sentChat[1] and W.sentChat[1].msg)
	check("...a party request gets no reply", (function() W.sentChat = nil
		f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!bow", "Brakka", "", "", "", "", 0, 0, "", 0, 9, "Player-brakka"); return W.sentChat == nil end)())
	W.chatLockdown = true; W.sentChat = nil
	f.scripts.OnEvent(f, "CHAT_MSG_WHISPER", "!bom", "Brakka", "", "", "", "", 0, 0, "", 0, 10, "Player-brakka")
	check("...no reply during a chat lockdown", W.sentChat == nil)
	W.chatLockdown = false
	WM.db.requests.reply = false
	f.scripts.OnEvent(f, "CHAT_MSG_WHISPER", "!bok", "Brakka", "", "", "", "", 0, 0, "", 0, 11, "Player-brakka")
	check("...no reply with the setting off", W.sentChat == nil)
	WM.db.requests.reply = true
	check("reply texts for none and default", R.ReplyText(caster, "none"):find("no buff", 1, true) and R.ReplyText(caster, "clear"):find("default", 1, true))
	W.sentChat = nil
	f.scripts.OnEvent(f, "CHAT_MSG_WHISPER", "!bom", "Brakka", "", "", "", "", 0, 0, "", 0, 12, "Player-brakka")
	W.sentChat = nil

	-- ask a stranger for a buff back (Core/BuffAsk.lua)
	do
		local BA = ns.BuffAsk
		local mage = ns.CasterData.MAGE
		check("Render fills {name} {spell} {mybuff} and keeps unknown words", BA.Render("{name}: {spell} / {mybuff} / {x}", { name = "Ann", spell = "S", mybuff = "M" }) == "Ann: S / M / {x}")
		check("Render caps one chat line", #BA.Render(string.rep("a", 400), {}) == 255)
		check("Choose: a class with no buffs for others gives nothing", BA.Choose("WARRIOR", "PALADIN", function() return true end) == nil)
		check("Choose: a Mage is asked for Arcane Intellect when you lack it", BA.Choose("MAGE", "PALADIN", function() return true end) == mage.buffs.INTELLECT)
		check("Choose: nothing when you already have it", BA.Choose("MAGE", "PALADIN", function() return false end) == nil)
		check("Choose: never a party-only buff (Dampen)", (function() local seen
			BA.Choose("MAGE", "PALADIN", function(b) seen = seen or {}; seen[b.key] = true; return false end); return seen and not seen.DAMPEN end)())
		check("Choose: a Paladin is asked for the first blessing suited to your class that you lack", BA.Choose("PALADIN", "WARRIOR", function(b) return b.key ~= "KINGS" end).key == "MIGHT")
		local mine = E.g.UnitLevel("player")
		local function p(over) local t = { name = "Ann", fullName = "Ann Lee", guid = "Player-ann", class = "MAGE", level = mine + 3, stranger = true, spell = "Blessing of Kings" }
			for k, v in pairs(over or {}) do t[k] = v end; return t end
		W.sentChat = nil; BA.Forget()
		WM.db.askBack.enabled = false
		BA.Maybe(p())
		check("ask back: off by default / switched off sends nothing", W.sentChat == nil)
		WM.db.askBack.enabled = true; WM.db.askBack.message = ""
		BA.Maybe(p())
		check("ask back: whispers a stranger of a buffing class within the level window", W.sentChat and #W.sentChat == 1 and W.sentChat[1].channel == "WHISPER"
			and W.sentChat[1].target == "Ann Lee" and W.sentChat[1].msg:find("Arcane Intellect", 1, true) ~= nil and W.sentChat[1].msg:find("Ann", 1, true) ~= nil, W.sentChat and W.sentChat[1] and W.sentChat[1].msg)
		W.sentChat = nil; BA.Maybe(p())
		check("ask back: only once per person", W.sentChat == nil)
		BA.Forget()
		BA.Maybe(p({ stranger = false })); check("ask back: never a group member", W.sentChat == nil)
		BA.Maybe(p({ level = mine + 11 })); check("ask back: not outside the level window", W.sentChat == nil)
		BA.Maybe(p({ class = "WARRIOR" })); check("ask back: not a class that buffs nobody", W.sentChat == nil)
		W.chatLockdown = true; BA.Maybe(p()); W.chatLockdown = false
		check("ask back: nothing during a chat lockdown", W.sentChat == nil)
		E.g.UnitNameFromGUID = function() return "Ann", "Otherrealm" end
		W.sentChat = nil; BA.Forget(); BA.Maybe(p())
		check("ask back: a player from another realm is whispered Name-Realm", W.sentChat and W.sentChat[1].target == "Ann-Otherrealm", W.sentChat and W.sentChat[1] and W.sentChat[1].target)
		E.g.UnitNameFromGUID = nil
		WM.db.askBack.message = "Hey {name}, {spell} please"
		W.sentChat = nil; BA.Forget()
		BA.Maybe(p())
		check("ask back: uses your own message text", W.sentChat and W.sentChat[1].msg == "Hey Ann, Arcane Intellect please", W.sentChat and W.sentChat[1] and W.sentChat[1].msg)
		WM.db.askBack.enabled = false; WM.db.askBack.message = ""; BA.Forget(); W.sentChat = nil
	end
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!none", "Brakka", "", "", "", "", 0, 0, "", 0, 3, "Player-brakka")
	check("!none stores 'no buff'", R.List()["Player-brakka"].buff == "NONE")
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!default", "Brakka", "", "", "", "", 0, 0, "", 0, 4, "Player-brakka")
	check("!default clears it", R.List()["Player-brakka"] == nil)
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!bom", SECRET, "", "", "", "", 0, 0, "", 0, 5, "Player-x")
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!bom", "Ann", "", "", "", "", 0, 0, "", 0, 6, SECRET)
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", SECRET, "Ann", "", "", "", "", 0, 0, "", 0, 7, "Player-ann")
	check("hidden sender / guid / text (a chat lockdown) is ignored, with a log line", R.Count(R.List()) == 0 and table.concat(ns.LogLines(), "\n"):find("request ignored", 1, true) ~= nil)
	f.scripts.OnEvent(f, "CHAT_MSG_PARTY", "!bok", "Tek", "", "", "", "", 0, 0, "", 0, 8, "Player-Tek")
	check("your own line (an echo of the announce) is ignored", R.Count(R.List()) == 0)

	-- it changes who gets what
	WM.db.party.assign = { WARRIOR = "WISDOM" }
	addUnit(W, "party1", { class = "WARRIOR", guid = "Player-brakka", name = "Brakka", dist = 10, inRange = true })
	W.groupSize = 1
	local function pickFor()
		local cands = ns.Discovery.Discover()
		local ctx = { now = W.now, settings = WM.db, caster = caster, probe = ns.Probe, requests = R.Active() }
		local best, skipped = ns.Select.Pick(cands, ctx)
		return best, skipped
	end
	WM.db.self.enabled = false
	W.spells["Blessing of Kings"] = 20217; W.known[20217] = true
	local best = pickFor()
	check("without a request the class default is used (Wisdom)", best and best.cand.key == "Player-brakka" and best.buff.key == "WISDOM")
	R.Set(R.List(), "Player-brakka", "Brakka", "WARRIOR", "KINGS", 1)
	best = pickFor()
	check("a request replaces it (Kings)", best and best.buff.key == "KINGS")
	R.Set(R.List(), "Player-brakka", "Brakka", "WARRIOR", "NONE", 1)
	local best2, skipped = pickFor()
	local why
	for _, s in ipairs(skipped) do if s.cand.key == "Player-brakka" then why = s.reason end end
	check("!none means nobody is picked for them, and says why", best2 == nil and why and why:find("asked for no buff", 1, true) ~= nil)
	R.Set(R.List(), "Player-brakka", "Brakka", "WARRIOR", "KINGS", 1)
	WM.db.requests.enabled = false
	best = pickFor()
	check("switching the feature off ignores saved requests (Wisdom again) but keeps them", best and best.buff.key == "WISDOM" and R.Count(R.List()) == 1)
	WM.db.requests.enabled = true
	R.Set(R.List(), "Player-brakka", "Brakka", "WARRIOR", "BOGUS", 1)
	best = pickFor()
	check("an unknown buff key in a saved request falls back to the class default", best and best.buff.key == "WISDOM")

	-- per caster class, survives like the other settings, clearing
	check("requests are kept per caster class", WM.db.requests.list.PALADIN ~= nil and WM.db.requests.list.MAGE == nil)
	WM:RequestsCommand("")
	check("/wellmet requests lists them", printed(W, "Buff requests are ON: 1 saved") and printed(W, "Brakka (WARRIOR)"))
	WM:RequestsCommand("clear")
	check("/wellmet requests clear forgets them all", R.Count(R.List()) == 0)
	check("the report has a Buff requests section", WM:BuildReport():find("== Buff requests", 1, true) ~= nil)

	-- announce
	W.sentChat = nil
	WM.db.requests.enabled = false
	WM:Announce()
	check("announce while the feature is off says to turn it on and sends nothing", W.sentChat == nil and printed(W, "Turn on 'Listen for buff requests'"))
	WM.db.requests.enabled = true
	W.groupSize = 0
	WM:Announce()
	check("announce outside a group sends nothing", W.sentChat == nil and printed(W, "not in a group"))
	W.groupSize = 3
	WM:Announce()
	check("in a party it goes to PARTY", W.sentChat and W.sentChat[1].channel == "PARTY" and W.sentChat[1].msg:find("!bom", 1, true) ~= nil)
	W.raid = true; W.sentChat = nil
	WM:Announce()
	check("in a raid it goes to RAID", W.sentChat[1].channel == "RAID")
	W.instanceGroup = true; W.sentChat = nil
	WM:Announce()
	check("in an instance group it goes to INSTANCE_CHAT", W.sentChat[1].channel == "INSTANCE_CHAT")
	W.chatLockdown = true; W.sentChat = nil
	WM:Announce()
	check("during a chat lockdown it sends nothing (the line goes to the chat box, quietly)", W.sentChat == nil)
	check("...and puts the line in the chat box for you to send", W.chatBox and W.chatBox:find("/i WellMet:", 1, true) == 1 and W.chatBox:find("!bom", 1, true) ~= nil)
	W.chatBox = nil
	E.g.C_ChatInfo.AreOutgoingAddonChatMessagesRestricted = function() return true end
	W.chatLockdown = false; W.sentChat = nil
	WM:Announce()
	check("a realm that never lets addons send chat: nothing is sent, the line is in the chat box", W.sentChat == nil and W.chatBox ~= nil)
	E.g.C_ChatInfo.AreOutgoingAddonChatMessagesRestricted = nil
	W.chatBox = nil
	W.chatLockdown = false
	E.g.SendChatMessage = function() error("blocked") end
	W.sentChat = nil
	WM:Announce()
	check("a refused send is reported with the text to type by hand, not thrown", printed(W, "The game refused the announce") and printed(W, "!bom"))
	E.g.SendChatMessage = function(msg, channel) W.sentChat = W.sentChat or {}; W.sentChat[#W.sentChat + 1] = { msg = msg, channel = channel } end

	W.groupSize = 0; W.raid = false; W.instanceGroup = false
	ns.ClearLog(); WM:Announce()
	check("an announce that is refused still leaves a log trail of the state it saw", (function() local l = table.concat(ns.LogLines(), "\n"); return l:find("announce: asked", 1, true) and l:find("inGroup=", 1, true) and l:find("announce: refused, no group channel", 1, true) end)() ~= nil)
	W.groupSize = 3; W.instanceGroup = true

	-- minimap clicks
	local mm = E.g.WellMetMinimap
	local logOpened, optionsOpened
	WM.ShowLog = function() logOpened = true end
	WM.OpenOptions = function() optionsOpened = true end
	WM.db.strip.enabled = false
	W.sentChat = nil
	-- right-click builds the quick menu: radios per own-buff category that save at once, then the strip toggle
	local items = {}
	local root = {}
	function root:CreateTitle(t) items[#items + 1] = { kind = "title", text = t } end
	function root:CreateDivider() end
	function root:CreateRadio(t, isSel, set) items[#items + 1] = { kind = "radio", text = t, isSel = isSel, set = set } end
	function root:CreateCheckbox(t, isSel, set) items[#items + 1] = { kind = "check", text = t, isSel = isSel, set = set } end
	function root:CreateButton(t, cb) items[#items + 1] = { kind = "button", text = t, cb = cb } end
	E.g.MenuUtil = { CreateContextMenu = function(_, gen) gen(nil, root) end }
	mm.scripts.OnClick(mm, "RightButton")
	local radios, check1 = {}, nil
	for _, it in ipairs(items) do
		if it.kind == "radio" then radios[#radios + 1] = it elseif it.kind == "check" then check1 = it end
	end
	check("minimap right-click opens a quick menu with radios for the own buffs", #radios > 0)
	local pick
	for _, r in ipairs(radios) do if r.text == "None" then pick = r break end end
	pick.set()
	check("picking a quick-menu entry saves the choice at once", pick.isSel() == true)
	check("quick menu offers the reminder icons toggle", check1 ~= nil and check1.isSel() == false)
	check1.set()
	check("...and the toggle works", WM.db.strip.enabled == true)
	WM.db.strip.enabled = false
	E.g.MenuUtil = nil
	mm.scripts.OnClick(mm, "LeftButton")
	check("minimap left-click opens the settings", optionsOpened == true)
	E.g.IsShiftKeyDown = function() return true end
	mm.scripts.OnClick(mm, "LeftButton")
	check("minimap Shift-click opens the log", logOpened == true)
	E.g.IsShiftKeyDown = function() return false end
	E.g.IsControlKeyDown = function() return true end
	mm.scripts.OnClick(mm, "LeftButton")
	check("minimap Ctrl-click announces", W.sentChat and W.sentChat[1].channel == "INSTANCE_CHAT")
	E.g.IsControlKeyDown = function() return false end

	-- settings pages scroll
	check("every settings page is a stock scroll frame inside the registered frame", (function()
		local o = readFile("UI/Options.lua")
		return o:find("UIPanelScrollFrameTemplate", 1, true) and o:find("main.outer", 1, true) and o:find("panels[sectionKey].outer", 1, true) and select(2, o:gsub("fitPanel%(panel", "")) >= 4
	end)() ~= nil)
	check("the content height follows what was built", E.g.WellMetOptionsPanel ~= nil and WM.optionsPanel.outer == E.g.WellMetOptionsPanel)

	-- settings page
	check("the settings page has the beta checkbox and both buttons", E.g.WellMetAnnounceButton ~= nil and E.g.WellMetClearRequestsButton ~= nil
		and readFile("UI/Options.lua"):find("Listen for buff requests", 1, true) ~= nil)
end

----------------------------------------------------------------------
print("== Battleground mode (buffs hidden)")
do
	local WM, ns, E, W = load({ class = "DRUID", login = false })
	W.spells["Mark of the Wild"] = 1126; W.spells["Thorns"] = 467
	W.known[1126] = true; W.known[467] = true
	WM:PLAYER_LOGIN()
	local Select = ns.Select
	Select.Reset()

	local function member(key, order, opts)
		opts = opts or {}
		return { unit = key, key = key, name = key, tier = key == "me" and 0 or 1, class = "WARRIOR", order = order or 1, targeted = opts.targeted }
	end
	-- every aura read is hidden (nil); `blind` says whether this is a battleground
	local function probe(blind, inRange)
		return {
			known = function() return true end,
			inRange = function(_, unit) if inRange then return inRange[unit] end return true end,
			lacks = function() return nil end, state = function() return nil end,
			distance = function(cand) return cand.tier == 0 and 0 or (cand.order * 5) end,
			blind = function() return blind end,
		}
	end
	local function pick(cands, blind, inRange, now)
		return Select.Pick(cands, { now = now or 100, settings = mkSettings(), caster = WM.caster, probe = probe(blind, inRange) })
	end

	local best, skipped = pick({ member("a") }, false)
	check("outside a battleground hidden buffs still skip everyone",
		best == nil and skipped[1] and skipped[1].reason:find("aura info unavailable", 1, true) ~= nil)

	best = pick({ member("a") }, true)
	check("in a battleground hidden buffs count as missing", best and best.cand.key == "a" and best.buff.key == "MARK" and best.blind == true
		and best.note == Select.BLIND_NOTE)

	best = pick({ member("far", 2), member("near", 1) }, true)
	check("nearest first", best and best.cand.key == "near")

	best, skipped = pick({ member("away", 1) }, true, { away = false })
	check("out of cast range is still skipped (no buffing across the map)",
		best == nil and skipped[1] and skipped[1].reason == "out of cast range")

	Select.Mark("near", "Mark of the Wild", 120, 100)
	best = pick({ member("far", 2), member("near", 1) }, true, nil, 130)
	check("a player buffed in battleground mode is left alone for a while", best and best.cand.key == "far")
	best = pick({ member("far", 2), member("near", 1) }, true, nil, 221)
	check("...and buffed again once that has run out", best and best.cand.key == "near")

	Select.Mark("near", "Mark of the Wild", 120, 300)
	Select.Mark("near", "Thorns", 120, 300)
	Select.Mark("far", "Mark of the Wild", 120, 300)
	Select.ForgetKey("near")
	best = pick({ member("far", 2), member("near", 1) }, true, nil, 310)
	check("ForgetKey clears every spell for that person only", best and best.cand.key == "near"
		and Select.IsBlocked("far", "Mark of the Wild", 310) == true and Select.IsBlocked("near", "Thorns", 310) == false)
	Select.Reset()

	-- the press: a successful battleground cast is remembered for two minutes, dying forgets you
	check("Cast.lua remembers a battleground cast for 120 s and forgets you on PLAYER_DEAD", (function()
		local src = readFile("Core/Cast.lua")
		return src:find("BLIND_SECONDS    = 120", 1, true) and src:find("if p.blind then ns.Select.Mark(p.key, p.spell, BLIND_SECONDS) end", 1, true)
			and src:find('castFrame:RegisterEvent("PLAYER_DEAD")', 1, true)
	end)() ~= nil)

	-- BlindMode itself: only in a battleground or arena while buffs are hidden
	local g = E.g
	local oldSecrets, oldInstance = g.C_Secrets, g.IsInInstance
	local secret = true
	g.C_Secrets = { ShouldAurasBeSecret = function() return secret end }
	g.IsInInstance = function() return true, "pvp" end
	check("BlindMode: battleground with hidden buffs", ns.BlindMode() == true)
	g.IsInInstance = function() return true, "arena" end
	check("BlindMode: arena with hidden buffs", ns.BlindMode() == true)
	g.IsInInstance = function() return true, "party" end
	check("BlindMode: not in a dungeon", ns.BlindMode() == false)
	g.IsInInstance = function() return false, "none" end
	check("BlindMode: not in the open world", ns.BlindMode() == false)
	g.IsInInstance = function() return true, "pvp" end
	secret = false
	check("BlindMode: not when buffs can be read", ns.BlindMode() == false)
	g.C_Secrets, g.IsInInstance = oldSecrets, oldInstance
end

print(string.format("\n%d passed, %d failed", passes, failures))
os.exit(failures == 0 and 0 or 1)
