-- JX Big Pockets 0.89 | VISE 0.9.8 | game 1.0.2.1
-- Scuba outfit routines adapted from Scuba Anywhere 1.0.1 by nilszh.
-- https://github.com/nilszh/scuba-anywhere/tree/3d8cce2092f22af157dc05b73d435583510b9cdb
--[[
MIT License

Copyright (c) 2026 nilszh

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]
local UI = require("ui_kit")
local Draw = UI.draw
local LOG = "JX Portable Scuba Gear: "
local opened, equipped, blocked = false, false, true
local message, messageEnd = "", 0
local function notice(text, _on)
    message, messageEnd = text, vise.time.clock() + 2.4
end
local strings = {gear_on="Scuba gear equipped", gear_off="Scuba gear removed",
    gear_fail="Outfit unavailable. Try again on shore.", busy="Wait until you are back in free roam."}
local function T(key) return strings[key] or key end
local CHECK_S = 0.25 -- how often the outfit is checked
local SETTLE_S = 1.5 -- the game needs this long to change clothes
local BAG_NEAR = 6 -- an outfit change this close to a dive bag is the player's own
local TRIES = 2 -- times to put the gear back on before waiting for calmer times

-- The game's outfit slots (a character's "active outfit hash") and ped flags.
local FULL = 0x1D58649E -- scuba gear with the tank
local LIGHT = 0x687CB981 -- scuba gear without it
local SWIMWEAR = 0x44A72B72 -- what the game changes to when it takes the gear off by itself
local DEFAULT = 0x9D26590D -- the character's everyday clothes
local BODY = 0x3DB5F65A -- head, skin, hair: the other slots hold clothes only
local FLAGS = { 206, 425 } -- set by the game together with the gear; 206 = is scuba diver
local BAG_MODEL = vise.mm3_64("prop_am_equipment_diving_01a")
local TAG_KIND, TAG_SCUBA = vise.joaat("pedappearance"), vise.joaat("scuba_gear")
local NAMES = { [vise.joaat("player_jason")] = "jason", [vise.joaat("player_lucia")] = "lucia" }

local N = vise.native.call

local function log(text: string)
	vise.log(LOG .. text)
end
-- Player ----------------------------------------------------------------------------------------------------

type Who = { ped: string, index: number, char: number, name: string }

local function player(): Who?
	local ped = N("PLAYER::PLAYER_PED_ID", "->h")
	if not vise.native.handle_valid(ped) or not N("ENTITY::DOES_ENTITY_EXIST", "h->b", ped) then
		return nil
	end
	local index = N("PLAYER::GET_PLAYER_INDEX", "->i32")
	local char = N("PLAYER::_GET_PLAYER_CHARACTER_HASH", "i32->u32", index)
	local name = NAMES[char]
	return if name then { ped = ped, index = index, char = char, name = name } else nil
end

-- Missions, cutscenes, character switches and death belong to the game.
local function hands_off(ped: string): boolean
	local ok, mission = pcall(vise.gameui.mission_flag)
	return (ok and mission == true)
		or N("ANIMSCENE::_IS_CUTSCENE_PLAYING", "->b")
		or N("PLAYER::_GET_PLAYER_CHARACTER_SWAP_ACTIVE", "->b")
		or N("PED::IS_PED_DEAD_OR_DYING", "h,b->b", ped, true)
end

local function in_vehicle(ped: string): boolean
	return N("PED::IS_PED_IN_ANY_VEHICLE", "h,b,b,b->b", ped, false, false, false)
end

local function is_inside(ped: string): boolean
	return N("INTERIOR::GET_INTERIOR_FROM_ENTITY", "h->i32", ped) ~= 0
end

local function outfit(char: number, base: boolean): number
	return N("PERSCHAR::_GET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,b->u32", char, base)
end

local function is_scuba(hash: number): boolean
	return hash == FULL or hash == LIGHT
end

local function wears_gear(ped: string): boolean
	return N("PED::_IS_PED_WEARING_ITEM_WITH_TAG", "h,u32,u32->b", ped, TAG_KIND, TAG_SCUBA)
end

local function set_flags(ped: string, on: boolean)
	for _, flag in FLAGS do
		if N("PED::GET_PED_CONFIG_FLAG", "h,i32->b", ped, flag) ~= on then
			N("PED::SET_PED_CONFIG_FLAG", "h,i32,b->", ped, flag, on)
		end
	end
end

local function describe(who: Who): string
	return string.format("%s outfit %08X (base %08X), gear worn %s, flags %s/%s, air %.0f s", who.name,
		outfit(who.char, false), outfit(who.char, true), tostring(wears_gear(who.ped)),
		tostring(N("PED::GET_PED_CONFIG_FLAG", "h,i32->b", who.ped, FLAGS[1])),
		tostring(N("PED::GET_PED_CONFIG_FLAG", "h,i32->b", who.ped, FLAGS[2])),
		N("PED::_GET_PED_UNDERWATER_BREATH_REMAINING", "h->f32", who.ped))
end

local function exists(h: string): boolean
	return N("ENTITY::DOES_ENTITY_EXIST", "h->b", h)
end

local function find_bag(x: number, y: number, z: number, radius: number): string?
	for _, mission in { true, false } do
		local h = N("OBJECT::GET_CLOSEST_OBJECT_OF_TYPE", "v3,f32,u64,u64,b->h", x, y, z, radius, BAG_MODEL, 0, mission)
		if vise.native.handle_valid(h) and exists(h) then
			return h
		end
	end
	return nil
end

-- Gear ------------------------------------------------------------------------------------------------------
-- What was worn before the gear (the outfit's hash and every piece) is kept per character in vise.storage, so it
-- survives a reload of the script.

local NO_ITEM = "0x0000000000000000" -- past the last piece of a collection
local LOAD_S = 8 -- seconds the game gets to load the clothes

local function collection(fill: (number) -> ()): number
	local c = N("MISC::_REQUEST_OUTFIT_COLLECTION", "->i32")
	local ok, err = pcall(fill, c)
	if not ok then
		N("MISC::_RELEASE_OUTFIT_COLLECTION", "i32->", c)
		error(err)
	end
	return c
end

local function pieces(c: number): { string }
	local out = {}
	for i = 0, 255 do
		local piece = N("VISE::_GET_OUTFIT_COLLECTION_ITEM", "i32,i32->u64", c, i)
		if piece == NO_ITEM then
			break
		end
		table.insert(out, piece)
	end
	return out
end

local function slot_pieces(char: number, hash: number): { string }
	local c = N("PERSCHAR::_GET_HANDLE_OF_PERSCHAR_OUTFIT", "u32,u32->u32", char, hash)
	return if c == 0xFFFF then {} else pieces(c)
end

local function worn_pieces(ped: string): { string }
	local out: { string } = {}
	local c = collection(function(c)
		N("MISC::_COPY_PED_OUTFIT_TO_COLLECTION", "h,i32->b", ped, c)
		out = pieces(c)
	end)
	N("MISC::_RELEASE_OUTFIT_COLLECTION", "i32->", c)
	return out
end

-- Body and clothes of a slot; nil when one of them is missing (never dress a ped without its body).
local function slot_look(char: number, hash: number): { string }?
	local body, clothes = slot_pieces(char, BODY), slot_pieces(char, hash)
	if #body == 0 or #clothes == 0 then
		return nil
	end
	for _, piece in clothes do
		table.insert(body, piece)
	end
	return body
end

type Job = { who: Who, coll: number, look: string?, hash: number, prev: number, from: number, until_: number,
	done: (boolean) -> () }
local job: Job? = nil

local function fill_air(who: Who)
	N("PLAYER::_PLAYER_SET_BREATH_PERCENT_REMAINING", "i32,f32->", who.index, 100)
end

local owner = vise.storage.get("owner")
local wanted = false -- the gear should be on
local last_hash = 0
local last_ped, last_char = "", 0
local resync = true -- look at what is worn first: after loading, death, a mission, a character switch
local settle_until = 0
local check_put_on = false
local verify_from, verify_until = 0, 0 -- between these, gear put on by this script is checked: the game may dress the old clothes again
local tries, tries_at, tries_vehicle = 0, 0, false

local function before(who: Who): number
	local hash = vise.storage.get("before_" .. who.name)
	if type(hash) == "table" and type(hash.hash) == "number" and not is_scuba(hash.hash) then
		return hash.hash
	end
	local base = outfit(who.char, true)
	return if base ~= 0 and not is_scuba(base) then base else DEFAULT
end

-- Dresses the character in these pieces and marks the outfit as worn. Takes a few ticks: see watch_job.
local function wear(who: Who, hash: number, look: { string }?, done: (boolean) -> ()): boolean
	if not look or #look == 0 or job then
		return false
	end
	local refused = 0
	local c = collection(function(c)
		for _, piece in look do
			if not N("MISC::_INSERT_OUTFIT_COLLECTION_ITEM", "i32,u64->b", c, piece) then
				refused += 1
			end
		end
	end)
	if refused > 0 or not N("VISE::_LOAD_OUTFIT_COLLECTION", "i32->b", c) then
		N("MISC::_RELEASE_OUTFIT_COLLECTION", "i32->", c)
		log(string.format("the game refused outfit %08X (%d of %d pieces)", hash, refused, #look))
		return false
	end
	local now = vise.time.clock()
	-- The outfit is marked first: marked after dressing, the game may answer by dressing the old clothes again.
	local prev = outfit(who.char, false)
	N("PERSCHAR::_SET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,u32,b->", who.char, hash, false)
	last_hash = hash
	job = { who = who, coll = c, look = nil, hash = hash, prev = prev, from = now, until_ = now + LOAD_S, done = done }
	return true
end

local function end_job()
	local j = job
	job = nil
	if j then
		N("MISC::_RELEASE_OUTFIT_COLLECTION", "i32->", j.coll)
	end
end

local function watch_job(now: number)
	local j = job
	if not j then
		return
	end
	local ok = false
	local current = player()
	if current and current.ped == j.who.ped and exists(j.who.ped) and not hands_off(j.who.ped) then
		j.look = j.look or N("MISC::_GET_APPEARANCE_OF_OUTFIT_COLLECTION", "i32->h", j.coll)
		if N("MISC::_HAS_OUTFIT_REQUEST_LOADED", "h->b", j.look) then
			local applied = N("INVENTORY::_APPLY_INVENTORY_ITEM_TO_PED", "h,h,b->b", j.who.ped, j.look, false)
			N("PERSCHAR::_SET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,u32,b->", j.who.char, j.hash, false)
			last_hash = j.hash
			settle_until = now + SETTLE_S
			ok = true
			log(string.format("outfit %08X put on after %.2f s%s", j.hash, now - j.from,
				if applied then "" else ", not applied"))
		elseif now < j.until_ then
			return
		end
	end
	end_job()
	if not ok then
		log(string.format("outfit %08X did not load", j.hash))
		if exists(j.who.ped) and outfit(j.who.char, false) == j.hash then
			N("PERSCHAR::_SET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,u32,b->", j.who.char, j.prev, false)
			last_hash = j.prev
		end
	end
	j.done(ok)
end

local function take_off(who: Who)
	local hash = before(who)
	local kept = vise.storage.get("before_" .. who.name)
	local function done(ok: boolean)
		if ok then
			wanted = false
			owner = ""
			vise.storage.set("owner", owner)
			set_flags(who.ped, false)
		end
		notice(T(if ok then "gear_off" else "gear_fail"), false)
	end
	-- The very pieces worn before; if the game no longer takes them, the outfit they belong to.
	local exact = type(kept) == "table" and type(kept.pieces) == "table" and #kept.pieces > 0
	if not (exact and wear(who, hash, kept.pieces, done)) and not wear(who, hash, slot_look(who.char, hash), done) then
		notice(T("gear_fail"), false)
	end
end

local function put_on(who: Who, quiet: boolean)
	local started = wear(who, FULL, slot_look(who.char, FULL), function(ok)
		if ok then
			owner = who.name
			vise.storage.set("owner", owner)
			wanted, check_put_on = true, not quiet
			verify_from, verify_until = vise.time.clock() + 0.2, vise.time.clock() + SETTLE_S + 5
			set_flags(who.ped, true)
			if not quiet then
				fill_air(who)
				notice(T("gear_on"), true)
			end
		elseif not quiet then
			notice(T("gear_fail"), false)
		end
	end)
	if not started and not quiet then
		notice(T("gear_fail"), false)
	end
end

local function toggle_gear(who: Who)
	local hash = outfit(who.char, false)
	if is_scuba(hash) then
		take_off(who)
		return
	end
	local worn = worn_pieces(who.ped)
	log(string.format("before: %s, %d pieces", describe(who), #worn))
	vise.storage.set("before_" .. who.name, { hash = hash, pieces = worn })
	tries = 0
	put_on(who, false)
end

local function watch_gear(who: Who, now: number)
	if job then
		return
	end
	local hash = outfit(who.char, false)

	-- Seen after the gear was taken off once: on the first try the game dresses the old clothes again within a
	-- quarter of a second and keeps the gear's outfit. A second try holds. Checked at once, so it is hardly seen.
	if wanted and who.ped == last_ped and now >= verify_from and now < verify_until and is_scuba(hash) and hash == last_hash and not wears_gear(who.ped) then
		if tries < TRIES then
			tries += 1
			log(string.format("the game put the old clothes back (%d pieces): gear on again", #worn_pieces(who.ped)))
			put_on(who, true)
		else
			verify_until = 0
			wanted = false
			set_flags(who.ped, false)
			local back = before(who)
			N("PERSCHAR::_SET_ACTIVE_PERSCHAR_OUTFIT_HASH", "u32,u32,b->", who.char, back, false)
			last_hash = back
			log("the game keeps putting the old clothes back: gear given up")
			notice(T("gear_fail"), false)
		end
		return
	end
	if now < settle_until then
		return
	end

	if check_put_on then
		check_put_on = false
		log(string.format("after: %s, %d pieces", describe(who), #worn_pieces(who.ped)))
	end

	if resync or who.ped ~= last_ped or who.char ~= last_char then
		resync = false
		last_ped, last_char, last_hash = who.ped, who.char, hash
		wanted, tries = owner == who.name and is_scuba(hash), 0
		log("now: " .. describe(who) .. ", inside " .. tostring(is_inside(who.ped)))
	end

	if hash ~= last_hash then
		local x, y, z = N("ENTITY::GET_ENTITY_COORDS", "h,b->v3", who.ped, true)
		local at_bag = find_bag(x, y, z, BAG_NEAR) ~= nil
		local inside = is_inside(who.ped)
		log(string.format("outfit %08X > %08X, at a bag %s, inside %s, vehicle %s", last_hash, hash, tostring(at_bag),
			tostring(inside), tostring(in_vehicle(who.ped))))
		if is_scuba(hash) then
			if not is_scuba(last_hash) and not wanted then
				vise.storage.set("before_" .. who.name, { hash = last_hash })
			end
			wanted = owner == who.name
		elseif wanted then
			-- The game takes the gear off by going back to the clothes from before or to swimwear. Anything else,
			-- and any change at a dive bag or inside a building, is the player changing clothes.
			local by_game = (hash == SWIMWEAR or hash == before(who)) and not at_bag and not inside
			if not by_game then
				wanted = false
				set_flags(who.ped, false)
				log("gear off")
			end
		end
		last_hash = hash
	end

	if not wanted then
		return
	end
	if is_scuba(hash) then
		if hash == FULL then
			set_flags(who.ped, true)
		end
		return
	end
	local vehicle = in_vehicle(who.ped)
	if vehicle ~= tries_vehicle or now - tries_at > 30 then
		tries, tries_vehicle = 0, vehicle
	end
	if tries < TRIES then
		tries += 1
		tries_at = now
		log("the game took the gear off: putting it back on")
		put_on(who, true)
	end
end
local function run(action: (Who) -> ())
	local who = player()
	if not who or job or resync or check_put_on or vise.time.clock() < settle_until or hands_off(who.ped) then
		notice(T("busy"), false)
		return
	end
	action(who)
end

-- Inventory. The icon is built from UI primitives so there is no texture to load.
local ink={12,17,29,0.96}
local paper={248,249,255,1}
local muted={175,186,202,1}
local sea={67,235,197,1}
local gold={255,192,60,1}
local scale=0.56
local function scuba(x,y)
    local function box(a,b,w,h,r,c) a,b,w,h,r=a*scale,b*scale,w*scale,h*scale,r*scale if r<=2.8 then Draw.rect(x+a,y+b,w,h,c) else Draw.round_rect(x+a,y+b,w,h,r,c) end end
    local function dot(a,b,d,c) Draw.shape("circle",x+a*scale,y+b*scale,d*scale,d*scale,c) end
    box(22,9,10,14,2,paper)
    box(17,7,20,5,2,muted)
    box(12,18,30,65,11,gold)
    box(17,24,4,50,2,{255,228,145,1})
    box(11,35,32,7,1,ink)
    box(11,63,32,7,1,ink)
    box(14,79,26,6,2,muted)
    box(29,12,41,23,9,paper)
    box(29,16,37,19,6,{23,46,57,1})
    box(34,32,51,32,11,ink)
    box(37,35,45,26,8,paper)
    for _,a in {41,61} do
        box(a,39,17,17,5,{18,114,139,1})
        Draw.line(x+(a+4)*scale,y+49*scale,x+(a+10)*scale,y+43*scale,1,sea)
    end
    box(54,53,11,10,4,ink)
    box(47,65,25,6,3,paper)
    dot(51,62,17,ink)
    dot(55,66,9,sea)
    dot(77,15,7,sea)
    dot(85,6,4,paper)
end
local selected=1
-- One persistent, on-foot bookmark. Store names and transforms, never live handles.
local slotKey="foot_position_v1"
local function validPoint(p)
    if type(p)~="table" or (p.name~="jason" and p.name~="lucia") then return false end
    for _,k in {"x","y","z","h"} do
        if type(p[k])~="number" or not (math.abs(p[k])<100000) then return false end
    end
    return true
end
local function validMark(m)
    return type(m)=="table" and validPoint(m.first) and (m.second==nil or
        (validPoint(m.second) and m.first.name~=m.second.name))
end
local mark=vise.storage.get(slotKey)
if not validMark(mark) then mark=nil end
local warp=nil
local function point(ped,name)
    local x,y,z=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",ped,true)
    return {name=name,x=x,y=y,z=z,h=N("ENTITY::GET_ENTITY_HEADING","h->f32",ped)}
end
local function partner(who)
    local other=N("PLAYER::_GET_PARTNER_PED","->h")
    if not vise.native.handle_valid(other) or other==who.ped or not exists(other) then return nil end
    local name=NAMES[N("PLAYER::_GET_PARTNER_PLAYER_CHARACTER_HASH","->u32")]
    if not name or name==who.name or N("PED::IS_PED_DEAD_OR_DYING","h,b->b",other,true) then return nil end
    local x,y,z=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",who.ped,true)
    local a,b,c=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",other,true)
    if (a-x)^2+(b-y)^2+(c-z)^2>30^2 then return nil end
    return {name=name,ped=other}
end
local function describeMark(m)
    if not m then return "No saved position" end
    return if m.second then "Jason + Lucia" elseif m.first.name=="jason" then "Jason" else "Lucia"
end
local function savePosition(who)
    if in_vehicle(who.ped) then notice("On foot only.",false) return end
    local buddy=partner(who)
    if buddy and in_vehicle(buddy.ped) then notice("Both must be on foot.",false) return end
    local m={first=point(who.ped,who.name)}
    if buddy then m.second=point(buddy.ped,buddy.name) end
    if not validMark(m) or not vise.storage.set(slotKey,m) then notice("Could not save position.",false) return end
    mark=m
    notice("Saved: "..describeMark(m),true)
    log("position saved "..describeMark(m))
end
local function targets(who,m)
    if not who or hands_off(who.ped) or in_vehicle(who.ped) then return nil,"Free roam on foot only." end
    if not m.second then
        if who.name~=m.first.name then return nil,"Switch to "..describeMark(m).." first." end
        return {{ped=who.ped,to=m.first}}
    end
    local buddy=partner(who)
    if not buddy or in_vehicle(buddy.ped) then return nil,"Both must be nearby and on foot." end
    local first=who.name==m.first.name
    return {{ped=who.ped,to=if first then m.first else m.second},
        {ped=buddy.ped,to=if first then m.second else m.first}}
end
local function endWarp()
    local w=warp
    warp=nil
    if not w then return end
    if w.scene then pcall(N,"STREAMING::LOAD_SCENE_STOP","->") end
    if w.focus then pcall(N,"STREAMING::CLEAR_FOCUS","->") end
end
local function loadPosition(who)
    if not mark then notice("Save a position first.",false) return end
    local group,reason=targets(who,mark)
    if not group then notice(reason,false) return end
    if N("STREAMING::IS_LOAD_SCENE_ACTIVE","->b") then notice("Streaming busy. Try again.",false) return end
    local p=group[1].to
    warp={group=group,start=vise.time.clock(),ready=0,focus=true}
    N("STREAMING::SET_FOCUS_POS_AND_VEL","v3,v3->",p.x,p.y,p.z,0,0,0)
    warp.scene=N("STREAMING::LOAD_SCENE_START_SPHERE","v3,f32,i32->b",p.x,p.y,p.z,65,0)
    notice("Loading position...",true)
end
local function place(ped,p)
    N("ENTITY::SET_ENTITY_COORDS_NO_OFFSET","h,v3,b,b,b,f32->",ped,p.x,p.y,p.z,false,false,false,0.0)
    N("ENTITY::SET_ENTITY_HEADING","h,f32->",ped,p.h)
    N("ENTITY::SET_ENTITY_VELOCITY","h,v3->",ped,0,0,0)
end
local function advanceWarp(now)
    local w=warp
    if not w then return end
    if not opened or now-w.start>8 then endWarp() notice("Position load cancelled.",false) return end
    local ready=not w.scene or N("STREAMING::IS_LOAD_SCENE_LOADED","->b")
    for _,t in ipairs(w.group) do
        local p=t.to
        N("STREAMING::REQUEST_COLLISION_AT_COORD","v3->",p.x,p.y,p.z)
        if not N("ENTITY::HAS_COLLISION_LOADED_AROUND_POSITION","v3->b",p.x,p.y,p.z) then ready=false end
    end
    w.ready=if ready then w.ready+1 else 0
    if w.ready<3 or now-w.start<0.25 then return end
    local group,reason=targets(player(),mark)
    if not group then endWarp() notice(reason,false) return end
    for i,t in ipairs(group) do
        if t.ped~=w.group[i].ped then endWarp() notice("Character changed. Cancelled.",false) return end
        t.origin=point(t.ped,t.to.name)
    end
    for i,t in ipairs(group) do
        local ok,err=pcall(place,t.ped,t.to)
        if not ok then
            for j=1,i do pcall(place,group[j].ped,group[j].origin) end
            error(err)
        end
    end
    endWarp()
    log("loaded position "..describeMark(mark))
    notice("Loaded: "..describeMark(mark),true)
end
local function positionError(err)
    endWarp()
    log("position error "..tostring(err))
    notice("Position unavailable.",false)
end
local function textAt(str,x,y,size,color,strong,align)
    Draw.text(str,x,y,{size=size*0.5,color=color,bold=strong,align=align or "left",capline=true})
end
-- Each supported pickup owns its storage flag and live object.
local releaseAt=0
local function hands(ped)
    local function get(name)
        local h=N(name,"h->h",ped)
        if vise.native.handle_valid(h) and exists(h) then return h end
        return nil
    end
    return get("ENTITY::_GET_ENTITY_ATTACHED_TO_PED_LEFT_HAND"),get("ENTITY::_GET_ENTITY_ATTACHED_TO_PED_RIGHT_HAND")
end
local knownFood={}
local items={}
local function portion(h)
    local limit=N("OBJECT::_GET_ENTITY_ITEM_USE_LIMIT","h->u32",h)
    local used=N("OBJECT::_GET_ENTITY_ITEM_USE_COUNT","h->u32",h)
    if limit>0 and limit<1000 and used<=limit then
        return {left=limit-used,total=limit}
    end
end
local function portionText(item)
    local v=item.portion
    if type(v)~="table" or type(v.left)~="number" or type(v.total)~="number"
        or v.total<=0 or v.left<0 or v.left>v.total then return "Amount unknown" end
    return string.format("%d/%d %s left",v.left,v.total,if item.food then "bites" else "sips")
end
local Stack={key="food_grid_v1",limit=32,slots={},types={},views={}}
local function intact(v)
    return type(v)=="table" and type(v.total)=="number" and v.total>0 and v.left==v.total
end
function Stack.add(slots,key,v,reserved)
    local free=nil
    local used=reserved
    for i=1,25 do
        local r=slots[i]
        if r then
            used+=1
            if r.key==key and r.qty<Stack.limit and intact(v) and intact(r.portion) and r.portion.total==v.total then
                r.qty+=1
                return i
            end
        elseif not free then free=i end
    end
    if used>=25 or not free then return nil end
    slots[free]={key=key,qty=1,portion=v or false}
    return free
end
function Stack.remove(slots,i,key)
    local r=slots[i]
    if not r or r.key~=key then return false end
    if r.qty==1 then slots[i]=nil else r.qty-=1 end
    return true
end
function Stack.pack(slots)
    local save={version=1}
    for i,r in slots do save["s"..i]=r end
    return save
end
function Stack.unpack(save)
    local slots={}
    if type(save)~="table" or save.version~=1 then return nil end
    for i=1,25 do
        local r=save["s"..i]
        if r~=nil then
            if type(r)~="table" or not Stack.types[r.key] or type(r.qty)~="number"
                or r.qty<1 or r.qty>Stack.limit or r.qty%1~=0
                or (r.qty>1 and not intact(r.portion)) then return nil end
            slots[i]=r
        end
    end
    return slots
end
function Stack.refresh()
    for _,it in Stack.types do it.full=false end
    for i=1,25 do
        local r=Stack.slots[i]
        local id=100+i
        Stack.views[id]=nil
        if r then
            local it=Stack.types[r.key]
            it.full=true
            Stack.views[id]=setmetatable({id=id,slot=i,owner=it,qty=r.qty,portion=r.portion},{__index=it})
        end
    end
end
function Stack.change(it,on,v)
    if Stack.locked then notice("Inventory unavailable.",false) return false end
    local nextSlots={}
    for i,r in Stack.slots do nextSlots[i]=table.clone(r) end
    local i=it.slot
    if on then
        i=Stack.add(nextSlots,it.key,v,Stack.reserved())
        if not i then notice("Pockets full.",false) return false end
    elseif not Stack.remove(nextSlots,i,it.key) then return false end
    if not vise.storage.set(Stack.key,Stack.pack(nextSlots)) then
        notice("Could not save pockets.",false)
        return false
    end
    Stack.slots=nextSlots
    it.slot=i
    Stack.refresh()
    if not on and selected==100+i and not nextSlots[i] then selected=1 end
    return true
end
function Stack.reserved()
    local n=0
    for _,obj in Stack.objects do if obj.full then n+=1 end end
    return n
end
function Stack.init(all,stereo)
    Stack.objects={}
    local live={}
    for _,obj in all do
        if not obj.hash then
            table.insert(Stack.objects,obj)
            table.insert(live,obj)
        end
    end
    for _,it in all do
        if it.hash and not it.alternate then
            Stack.types[it.key]=it
            table.insert(live,it)
        end
    end
    local save=vise.storage.get(Stack.key)
    if save==nil then
        -- Legacy flags remain untouched. The first successful edit writes the new grid.
        for _,it in all do
            if it.hash and it.full then
                local base=it.alternate or it
                if not Stack.add(Stack.slots,base.key,it.portion,Stack.reserved()) then Stack.locked=true end
            end
        end
    else
        local slots=Stack.unpack(save)
        if slots then Stack.slots=slots else Stack.locked=true end
    end
    if Stack.locked then log("Food grid unavailable, storage preserved") end
    Stack.refresh()
    return live
end
local function makePickup(item)
    item.full=vise.storage.get(item.key)==true
    if item.full and item.hash then item.portion=vise.storage.get(item.key.."_portion") end
    local function matches(h)
        if not h or not vise.native.handle_valid(h) or not exists(h) then return false end
        if item.drink or item.food then
            return N("ENTITY::_GET_OBJECT_ITEM_HASH","h->u32",h)==item.hash
        end
        return N("ENTITY::GET_ENTITY_MODEL","h->u64",h)==item.model
    end
    local function carried(ped)
        local h=N("PED::_GET_FIRST_ENTITY_PED_IS_CARRYING","h->h",ped)
        return if vise.native.handle_valid(h) and exists(h) then h else nil
    end
    local function nearby(p)
        for _,mission in {true,false} do
            local h=N("OBJECT::GET_CLOSEST_OBJECT_OF_TYPE","v3,f32,u64,u64,b->h",p.x,p.y,p.z,1.35,item.model,0,mission)
            if matches(h) then return h end
        end
    end
    local function reveal(h)
        N("ENTITY::SET_ENTITY_VISIBLE","h,b->",h,true)
        N("ENTITY::SET_ENTITY_COLLISION","h,b,b->",h,true,true)
        N("ENTITY::FREEZE_ENTITY_POSITION","h,b->",h,false)
    end
    local function setPocket(on,h)
        if item.hash then
            local amount=nil
            if on then
                local ok,v=pcall(portion,h)
                if ok then amount=v end
            end
            return Stack.change(item,on,amount)
        end
        if not vise.storage.set(item.key,on) then
            notice("Could not save item status.",false)
            return false
        end
        item.full=on
        if not on and selected==item.id then selected=1 end
        return true
    end
    local function finishTakeOut(h,ped)
        if not setPocket(false) then return end
        opened=false
        releaseAt=vise.time.clock()+0.20
        messageEnd=0
        local who=player()
        if not who or who.ped~=ped or hands_off(ped) or in_vehicle(ped) or carried(ped) then
            notice(item.label.." placed nearby.",true)
            return
        end
        local x,y,z=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",h,true)
        local a,b,c=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",ped,true)
        if (a-x)^2+(b-y)^2+(c-z)^2>6.25 then
            notice(item.label.." left at the pickup spot.",true)
            return
        end
        -- Wait until the panel releases controls and the model has a carry configuration.
        item.handoff={ped=ped,h=h,start=vise.time.clock(),deadline=vise.time.clock()+2.5}
    end
    local function placeItem(h)
        if item.tea then
            -- Stage the cup upright while its carry config streams. Never drop it to trigger pickup.
            N("ENTITY::FREEZE_ENTITY_POSITION","h,b->",h,true)
            item.staged=h
            N("ENTITY::SET_ENTITY_ROTATION","h,v3,i32,b->",h,0,0,0,2,true)
            N("ENTITY::SET_ENTITY_VELOCITY","h,v3->",h,0,0,0)
        else
            N("OBJECT::PLACE_OBJECT_ON_GROUND_PROPERLY","h,b,b->b",h,false,false)
        end
    end
    local function unstage()
        local h=item.staged
        item.staged=nil
        if matches(h) then
            N("ENTITY::FREEZE_ENTITY_POSITION","h,b->",h,false)
            if not N("ENTITY::IS_ENTITY_ATTACHED_TO_ANY_PED","h->b",h) then
                N("ENTITY::SET_ENTITY_COLLISION","h,b,b,b->",h,true,true,false)
            end
        end
    end
    local function cupActive(p)
        return N("TASK::IS_PED_RUNNING_TASK_ITEM_INTERACTION","h,b->b",p.ped,false)
            and N("TASK::_GET_ITEM_INTERACTION_PROP_ENTITY","h,u32->h",p.ped,0)==p.h
    end
    local function inspect(stage,h,ped)
        if not item.food then return end
        local ok,err=pcall(function()
            if not matches(h) then log("Sandwich "..stage.." original unavailable") return end
            log("Sandwich "..stage.." same="..tostring(h==item.original).." key="..N("ENTITY::_GET_OBJECT_ITEM_HASH","h->u32",h)
                .." uses="..N("OBJECT::_GET_ENTITY_ITEM_USE_COUNT","h->u32",h).."/"..N("OBJECT::_GET_ENTITY_ITEM_USE_LIMIT","h->u32",h)
                .." state="..N("TASK::GET_ITEM_INTERACTION_STATE","h->u32",ped).." taskProp="..tostring(cupActive({ped=ped,h=h})))
        end)
        if not ok then log("Sandwich observation "..tostring(err)) end
    end
    -- Food needs the game's item action, which creates its own usable prop.
    local function endAction(success)
        local p=item.action
        item.action=nil
        if p and p.token>=0 then
            pcall(N,"PED::_UNLOAD_PED_ITEM_INTERACTION","h,i32->",p.ped,p.token)
        end
        if success then
            if setPocket(false) then
                if matches(item.cached) and item.cached~=p.prop then
                    N("OBJECT::DELETE_OBJECT","buf->",buffer.fromstring(item.cached))
                end
                item.cached=nil
                log(item.label.." native interaction confirmed")
            end
        else
            notice("Still in pocket. Try again on foot.",false)
        end
    end
    local function checkHands(ped)
        local left,right=hands(ped)
        if left and right then return false end
        local first=left or right
        local active=N("TASK::IS_PED_RUNNING_TASK_ITEM_INTERACTION","h,b->b",ped,false)
        if not first then return not active and not carried(ped),nil end
        if not active or not cupActive({ped=ped,h=first}) then return false end
        return knownFood[N("TASK::GET_ITEM_INTERACTION_ITEM_ID","h,b->u32",ped,true)]==true,first
    end
    local function beginAction(ped)
        if item.learnModel and (not item.model or item.act==0) then
            notice("Missing soda data. Kept in pocket.",false)
            return
        end
        local allowed,first=checkHands(ped)
        if not allowed then notice("Free a hand or finish your current action.",false) return end
        local act=if item.explicitAction then item.act else N("TASK::_GET_AVAILABLE_ITEM_INTERACTION","h,u32,u32->u32",ped,item.kind,item.hash)
        -- Taco Bomb can return no preload action while the actual request is eligible.
        local tacoFood=item.kind==0xe035c879 or item.kind==0x19c81959
        local token=-1
        if not tacoFood or act~=0 then
            if act==0 and first then act=item.act end
            if not tacoFood and act~=item.act then notice("Cannot use this here.",false) return end
            token=N("PED::_LOAD_PED_ITEM_INTERACTION","h,u32,u32,i32->i32",ped,item.hash,act,0)
            if token<0 then notice("Could not load item.",false) return end
        end
        item.action={ped=ped,first=first,token=token,start=vise.time.clock()}
        opened=false
        releaseAt=item.action.start+0.20
        messageEnd=0
    end
    local function advanceAction(p,now)
        local ped=p.ped
        local who=player()
        if not who or who.ped~=ped or in_vehicle(ped) then endAction(false) return end
        if not p.sent then
            if now-p.start<0.7 then return end
            local allowed,first=checkHands(ped)
            if hands_off(ped) or not allowed or first~=p.first then endAction(false) return end
            local args=buffer.create(2048)
            -- Native order header: item, default handle, interaction category, model.
            buffer.writeu32(args,0,item.hash)
            if item.explicitAction then buffer.writeu32(args,4,item.act) end
            buffer.writei32(args,8,-1)
            buffer.writeu32(args,12,item.kind)
            local model=item.model or "0xFD7B3145A81F0DCA" -- vise-validate: model-hash
            buffer.writeu32(args,24,tonumber(model:sub(11,18),16))
            buffer.writeu32(args,28,tonumber(model:sub(3,10),16))
            buffer.writef32(args,40,-1)
            buffer.writef32(args,44,-1)
            for i=59,65 do if i~=63 then buffer.writeu8(args,i,1) end end
            if item.food then
                buffer.writeu32(args,52,if p.first or item.explicitAction or item.hash==3754964253 then 0 else 1)
                buffer.writeu8(args,61,0)
            end
            if p.retry and now<p.retry then return end
            local can=N("TASK::CAN_START_ITEM_INTERACTION","h,buf->b",ped,args)
            local accepted=can and N("TASK::_START_ITEM_INTERACTION","h,buf->b",ped,args)
            log(item.label.." id="..item.hash.." eligible="..tostring(can).." accepted="..tostring(accepted))
            if not accepted then
                if not p.retry then p.retry=now+0.5 else endAction(false) end
                return
            end
            p.sent=now
            return
        end
        local left,right=hands(ped)
        local h=nil
        if p.first then
            if left==p.first then h=right elseif right==p.first then h=left end
        else
            h=left or right or carried(ped)
        end
        if h and h~=p.first and matches(h) and N("ENTITY::_GET_OBJECT_ITEM_HASH","h->u32",h)==item.hash then
            local active=cupActive({ped=ped,h=h}) and N("TASK::GET_ITEM_INTERACTION_ITEM_ID","h,b->u32",ped,true)==item.hash
            local standby=p.first and cupActive({ped=ped,h=p.first}) and N("ENTITY::GET_CARRIABLE_ENTITY_STATE","h->u32",h)==5
            if (active and N("OBJECT::_GET_ENTITY_ITEM_USE_LIMIT","h->u32",h)>0) or standby then
                p.prop=h
                if p.first then log("Both hands confirmed: "..item.label.." active="..tostring(active)) end
                endAction(true)
                return
            end
        end
        if now-p.sent>5 then log(item.label.." hand confirmation timed out") endAction(false) end
    end
    local function advanceHandoff(p,now)
        local who=player()
        if not who or who.ped~=p.ped or not matches(p.h) or hands_off(p.ped) or in_vehicle(p.ped) then
            item.handoff=nil
            return
        end
        local held=carried(p.ped)
        if held==p.h then
            item.handoff=nil
            log(item.label.." carry confirmed")
            return
        end
        if held or p.heldAt or now>=p.deadline then
            item.handoff=nil
            log(item.label.." pickup stopped: config="..tostring(p.config).." requested="..tostring(p.sent))
            notice(item.label.." nearby. Pick it up manually.",false)
            return
        end
        if p.sent or (not item.tea and now-p.start<0.22) then return end
        if not p.config then
            local cfg=N("ENTITY::_GET_CURRENT_OPTIMAL_CARRY_CONFIG","h,i32->u32",p.h,0)
            if cfg==0 then return end
            p.config=cfg
            N("TASK::_REQUEST_CARRIABLE_CONFIG","u32,h->",cfg,p.h)
            return
        end
        if not N("TASK::_HAS_REQUESTED_CARRIABLE_CONFIG_LOADED","u32,h->b",p.config,p.h) then return end
        if not N("PED::_CAN_PED_PICK_UP_ENTITY","h,h->b",p.ped,p.h) then return end
        local x,y,z=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",p.h,true)
        local a,b,c=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",p.ped,true)
        if (a-x)^2+(b-y)^2+(c-z)^2>3.24 then item.handoff=nil return end
        p.sent=true
        unstage()
        p.deadline=now+2.5
        N("TASK::TASK_CARRIABLE","h,u32,h,u32,i32->",p.h,p.config,p.ped,item.hand,0)
        log(item.label.." carry task requested config="..tostring(p.config))
    end
    local function takeOut(who)
        if item.wait or item.verifyAt or not item.full then return end
        if in_vehicle(who.ped) or (not item.hash and carried(who.ped)) then notice("Stand on foot with a free hand.",false) return end
        if item.hash then beginAction(who.ped) return end
        local x,y,z=N("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS","h,v3->v3",who.ped,item.offset,0.48,if item.tea then 0.1 else -0.55)
        local p={ped=who.ped,x=x,y=y,z=z,untilTime=vise.time.clock()+8}
        inspect("retrieving",item.cached,who.ped)
        if matches(item.cached) then
            local h=item.cached
            N("ENTITY::SET_ENTITY_COORDS_NO_OFFSET","h,v3,b,b,b,f32->",h,x,y,z,false,false,false,0.0)
            reveal(h)
            placeItem(h)
            item.cached=nil
            finishTakeOut(h,who.ped)
            log(item.label.." returned original")
        else
            if nearby(p) then notice("Move away from the other item.",false) return end
            local q=N("VISE::_CREATE_OBJECT","u64,v3,b->i32",item.model,x,y,z,false)
            if not q or q==0 then notice("Could not place item.",false) return end
            item.wait=p
        end
    end
    -- Q places a world object directly. Never start the Eat/Drink or handoff tasks.
    local function findDrop(p,radius)
        for _,mission in {true,false} do
            local h=N("OBJECT::GET_CLOSEST_OBJECT_OF_TYPE","v3,f32,u64,u64,b->h",p.x,p.y,p.z,radius,p.model,0,mission)
            if h and vise.native.handle_valid(h) and exists(h) and N("ENTITY::GET_ENTITY_MODEL","h->u64",h)==p.model then
                return h
            end
        end
    end
    local function dropOne(who)
        if not item.full or in_vehicle(who.ped) then notice("Drop items on foot.",false) return end
        local model=item.model or "0xFD7B3145A81F0DCA" -- vise-validate: model-hash
        if item.learnModel and not item.model then notice("Missing model. Kept in pocket.",false) return end
        local x,y,z=N("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS","h,v3->v3",who.ped,0,0.95,-0.45)
        local p={ped=who.ped,x=x,y=y,z=z,model=model,untilTime=vise.time.clock()+5,slot=item.slot}
        if not item.hash and matches(item.cached) then
            if N("ENTITY::IS_ENTITY_ATTACHED_TO_ANY_PED","h->b",item.cached) then notice("Item still held.",false) return end
            p.original=item.cached
        else
            if findDrop(p,1.3) then notice("Move away from the other item first.",false) return end
            local q=N("VISE::_CREATE_OBJECT","u64,v3,b->i32",model,x,y,z,false)
            if not q or q==0 then notice("Could not drop. Kept in pocket.",false) return end
        end
        item.dropPending=p
        notice("Dropping "..item.label.."...",true)
    end
    local function checkDrop(p,now)
        local h=p.original or findDrop(p,0.85)
        if not h or not vise.native.handle_valid(h) or not exists(h) then
            if now>=p.untilTime then
                item.dropPending=nil
                notice("Drop unconfirmed. Kept in pocket.",false)
                log(item.label.." drop timeout")
            end
            return
        end
        item.dropPending=nil
        if N("ENTITY::IS_ENTITY_ATTACHED_TO_ANY_PED","h->b",h) then notice("Item held. Kept in pocket.",false) return end
        if p.original then
            N("ENTITY::SET_ENTITY_COORDS_NO_OFFSET","h,v3,b,b,b,f32->",h,p.x,p.y,p.z,false,false,false,0.0)
            reveal(h)
        end
        local placed=N("OBJECT::PLACE_OBJECT_ON_GROUND_PROPERLY","h,b,b->b",h,false,false)
        local a,b,c=N("ENTITY::GET_ENTITY_COORDS","h,b->v3",h,true)
        local ok=placed and (a-p.x)^2+(b-p.y)^2<1 and math.abs(c-p.z)<1.5
        item.slot=p.slot
        if ok and setPocket(false) then
            if p.original then item.cached=nil end
            notice("Dropped "..item.label..".",true)
            log(item.label.." dropped one")
            return
        end
        if p.original then
            N("ENTITY::FREEZE_ENTITY_POSITION","h,b->",h,true)
            N("ENTITY::SET_ENTITY_COLLISION","h,b,b->",h,false,false)
            N("ENTITY::SET_ENTITY_VISIBLE","h,b->",h,false)
        else
            N("OBJECT::DELETE_OBJECT","buf->",buffer.fromstring(h))
        end
        notice("Could not place item. Kept in pocket.",false)
        log(item.label.." drop placement failed")
    end
    item.drop=dropOne
    -- Target the carried object's radio only. Audio errors must not block storage.
    local function stopStereo(h,verify)
        if not item.audio then return end
        local ok,err=pcall(N,"AUDIO::_TURN_ENTITY_RADIO_OFF","h->",h)
        if not ok then log(item.label.." off failed: "..tostring(err)) end
        if verify then
            local read,on=pcall(N,"AUDIO::_GET_ENTITY_RADIO_IS_ON","h->b",h)
            log("pocket radio on="..(if read then tostring(on) else "unknown"))
        end
    end
    -- Grocery food: reserve the stack slot before asking the game to stop eating.
    -- Never put this entity into the ordinary detached-object deletion queue.
    local function finishRelease(success,why)
        item.release=nil
        item.verifyAt=nil
        if not success then
            local undone=setPocket(false)
            notice(if undone then "Food not stored. Check your hand." else "Check your pocket count.",false)
            log(item.label.." release cancelled: "..why.." rollback="..tostring(undone))
            return
        end
        notice(item.label.." stored. Press I to take out.",true)
        log(item.label.." stored after release: "..why)
    end
    local function checkRelease(r,now)
        local h,ped=r.h,r.ped
        if not matches(h) then finishRelease(true,"original gone") return end
        if not vise.native.handle_valid(ped) or not exists(ped) then
            finishRelease(false,"player unavailable")
            return
        end
        local l,right=hands(ped)
        local eating=cupActive({ped=ped,h=h})
        -- Clearing the item task can leave the very same object in ordinary carry mode.
        if not eating and not r.detached and (l==h or right==h or carried(ped)==h)
            and N("ENTITY::IS_ENTITY_ATTACHED_TO_ENTITY","h,h->b",h,ped) then
            N("ENTITY::SET_ENTITY_AS_MISSION_ENTITY","h,b,b->",h,true,true)
            N("ENTITY::DETACH_ENTITY","h,b,b->",h,false,false)
            r.detached=true
            r.freeSince=nil
            inspect("detached after clear",h,ped)
            return
        end
        local linked=eating or carried(ped)==h or l==h or right==h
            or N("ENTITY::IS_ENTITY_ATTACHED_TO_ANY_PED","h->b",h)
        if linked then
            r.freeSince=nil
            if now>=r.deadline then finishRelease(false,"still linked") end
            return
        end
        if not r.freeSince then r.freeSince=now return end
        if now-r.freeSince<0.10 then return end
        if r.deleted then
            if now>=r.deleted+0.4 then finishRelease(false,"object retained") end
            return
        end
        inspect("released",h,ped)
        N("ENTITY::SET_ENTITY_AS_MISSION_ENTITY","h,b,b->",h,true,true)
        N("OBJECT::DELETE_OBJECT","buf->",buffer.fromstring(h))
        r.deleted=now
    end
    local function itemTick(now)
        item.prompt=false
        if item.dropPending then
            local ok,err=pcall(checkDrop,item.dropPending,now)
            if not ok then
                item.dropPending=nil
                log(item.label.." drop error "..tostring(err))
                notice("Drop failed. Check pockets.",false)
            end
            return
        end
        if item.release then
            local ok,err=pcall(checkRelease,item.release,now)
            if not ok and item.release then finishRelease(false,tostring(err)) end
            return
        end
        if item.action then
            local ok,err=pcall(advanceAction,item.action,now)
            if not ok then
                log(item.label.." action error "..tostring(err))
                if item.action then endAction(false) end
            end
            return
        end
        if item.verifyAt and now>=item.verifyAt then
            item.verifyAt=nil
            local h=item.cached
            local ped=N("PLAYER::PLAYER_PED_ID","->h")
            inspect("stored",h,ped)
            if matches(h) and vise.native.handle_valid(ped) and exists(ped) then
                local attached=N("ENTITY::IS_ENTITY_ATTACHED_TO_ENTITY","h,h->b",h,ped)
                local held=carried(ped)==h
                stopStereo(h,true)
                log(item.label.." check attached="..tostring(attached).." held="..tostring(held))
                if item.food and (attached or held) then
                    reveal(h)
                    item.cached=nil
                    setPocket(false)
                    notice("Sandwich still in hand.",false)
                    log("Sandwich storage cancelled: still held")
                    return
                end
                if attached or held then
                    -- A running carry task can reclaim the prop. Keep the saved model for retrieval.
                    N("ENTITY::DETACH_ENTITY","h,b,b->",h,false,false)
                    N("OBJECT::DELETE_OBJECT","buf->",buffer.fromstring(h))
                    if not matches(h) then
                        item.cached=nil
                        log(item.label.." removed from carry task")
                    else
                        reveal(h)
                        item.cached=nil
                        setPocket(false)
                        notice("Game retained item. Try again.",false)
                        log(item.label.." still held, storage rolled back")
                    end
                end
            end
        end
        if item.hash and item.cached and not item.verifyAt then
            -- Only discard the detached, hidden original after the carry check.
            local h=item.cached
            if matches(h) and not N("ENTITY::IS_ENTITY_ATTACHED_TO_ANY_PED","h->b",h) then
                N("OBJECT::DELETE_OBJECT","buf->",buffer.fromstring(h))
            end
            item.cached=nil
        end
        if item.staged and not item.handoff then unstage() end
        if item.handoff then
            local ok,err=pcall(advanceHandoff,item.handoff,now)
            if not ok or not item.handoff then unstage() end
            if not ok then
                item.handoff=nil
                log(item.label.." carry error "..tostring(err))
                notice("Pick up the item nearby.",false)
            end
            return
        end
        local p=item.wait
        if p then
            local h=nearby(p)
            if h then
                item.wait=nil
                placeItem(h)
                finishTakeOut(h,p.ped)
                log(item.label.." restored from storage")
            elseif now>p.untilTime then
                item.wait=nil
                notice(item.label.." not found. Check the ground.",false)
            end
            return
        end
        local down=vise.input.is_down("P")
        local pressed=(down and not item.wasDown) or vise.input.just_pressed("P")
        item.wasDown=down
        if blocked or warp or job or (not item.hash and item.full) or item.verifyAt then return end
        local ped=N("PLAYER::PLAYER_PED_ID","->h")
        if not vise.native.handle_valid(ped) or not exists(ped) then return end
        local h=carried(ped)
        local carryOnly=false
        if item.hash then
            if N("TASK::IS_PED_RUNNING_TASK_ITEM_INTERACTION","h,b->b",ped,false) then
                h=N("TASK::_GET_ITEM_INTERACTION_PROP_ENTITY","h,u32->h",ped,0)
            elseif item.food and item.explicitAction and matches(h) and item.act~=0
                and N("OBJECT::_GET_ENTITY_ITEM_USE_LIMIT","h->u32",h)>N("OBJECT::_GET_ENTITY_ITEM_USE_COUNT","h->u32",h) then
                carryOnly=true
            else
                return
            end
        end
        if opened or not matches(h) or in_vehicle(ped) then return end
        -- Never target the pack while a separate bottle is in use.
        if item.key=="lavazas_pack_v1" or item.key=="patriot_pack_v1" or item.key=="barracho_pack_v1" or item.key=="pindayho_pack_v1" then
            local l,r=hands(ped)
            if (l and r) or N("TASK::IS_PED_RUNNING_TASK_ITEM_INTERACTION","h,b->b",ped,false) then return end
        end
        local active=N("TASK::IS_PED_RUNNING_TASK_ITEM_INTERACTION","h,b->b",ped,false)
        if item.hash and not carryOnly and (not active or not cupActive({ped=ped,h=h})) then return end
        item.prompt=true
        if not item.detected then
            item.detected=true
            log(item.label.." detected: P available")
        end
        for _,key in {"INPUT_FRONTEND_PAUSE","INPUT_FRONTEND_PAUSE_ALTERNATE"} do
            N("PAD::DISABLE_CONTROL_ACTION","i32,u32,b->",0,vise.joaat(key),false)
        end
        if not pressed or hands_off(ped) then return end
        log("P pressed: pocket "..item.label)
        if not N("ENTITY::IS_ENTITY_ATTACHED_TO_ENTITY","h,h->b",h,ped) then
            notice("Wait for pickup to finish.",false)
            return
        end
        if not item.hash then
            local count=Stack.reserved()
            for _ in Stack.slots do count+=1 end
            if count>=25 then notice("Pockets full.",false) return end
        end
        if item.learnAction and not carryOnly then
            local action=N("TASK::GET_ITEM_INTERACTION_STATE","h->u32",ped)
            if N("TASK::GET_ITEM_INTERACTION_ITEM_ID","h,b->u32",ped,true)~=item.hash or action==0 or action==0xffffffff then
                notice(if item.food then "Wait for Eat, then press P." else "Wait for Drink, then press P.",false)
                return
            end
            if item.learnModel then
                local model=N("ENTITY::GET_ENTITY_MODEL","h->u64",h)
                if type(model)~="string" or #model~=18 or not model:match("^0[xX]%x+$") or model=="0x0000000000000000" then
                    notice("Wait for the cup, then press P.",false)
                    return
                end
                if item.model~=model then
                    if not vise.storage.set(item.learnModel,model) then notice("Could not save drink model.",false) return end
                    item.model=model
                    log(item.label.." learned model="..model)
                end
            end
            if item.act~=action then
                if not vise.storage.set(item.learnAction,action) then notice("Could not save item action.",false) return end
                item.act=action
                log(item.label.." item action="..action)
            end
        end
        -- Record the solo Candybox action before detaching the bar.
        if item.hash==1674809112 and N("TASK::GET_ITEM_INTERACTION_ITEM_ID","h,b->u32",ped,true)==item.hash then
            local l,r=hands(ped)
            if (l==h and not r) or (r==h and not l) then
                local action=N("TASK::GET_ITEM_INTERACTION_STATE","h->u32",ped)
                if action>0 and action~=0xffffffff then
                    item.act=action
                    vise.storage.set("candybox_action_v1",action)
                    log("Candybox solo action="..action)
                end
            end
        end
        if not setPocket(true,h) then return end
        item.prompt=false
        if item.food and item.explicitAction then
            item.original=h
            inspect("before release",h,ped)
            item.release={ped=ped,h=h,deadline=now+1.5}
            item.verifyAt=now+1.5
            if carryOnly then log(item.label.." resuming cleared carry") return end
            local ok,result=pcall(N,"TASK::_TASK_CLEAR_ITEM_INTERACTION","h,b,b,b->h",ped,true,true,false)
            if not ok then finishRelease(false,tostring(result)) return end
            log(item.label.." clear returned original="..tostring(result==h))
            return
        end
        item.cached=h
        local left,right=hands(ped)
        local paired=item.hash and left and right
        if item.food then
            item.original=h
            inspect("before P",h,ped)
        end
        local ok,err=pcall(function()
            N("ENTITY::SET_ENTITY_AS_MISSION_ENTITY","h,b,b->",h,true,true)
            if (item.food or paired) and cupActive({ped=ped,h=h}) then
                local claimed=N("TASK::_TAKE_ITEM_INTERACTION_ENTITY","h,b->h",ped,false)
                log("Sandwich claim matched="..tostring(claimed==h))
                inspect("after claim",h,ped)
            end
            if not matches(h) then return end
            N("ENTITY::DETACH_ENTITY","h,b,b->",h,false,false)
            if not item.food and not paired then N("TASK::CLEAR_PED_TASKS","h,b,b->",ped,false,false) end
            inspect("detached",h,ped)
            if matches(h) then
                N("ENTITY::FREEZE_ENTITY_POSITION","h,b->",h,true)
                N("ENTITY::SET_ENTITY_COLLISION","h,b,b->",h,false,false)
                N("ENTITY::SET_ENTITY_VISIBLE","h,b->",h,false)
                stopStereo(h,false)
            end
        end)
        if not ok then
            log("pocket detach failed "..tostring(err))
            if matches(h) then
                pcall(reveal,h)
                item.cached=nil
                setPocket(false)
                notice("Could not store item.",false)
                return
            end
        end
        item.verifyAt=now+0.4
        notice(item.label.." stored. Press I to take out.",true)
        log(item.label.." stored")
    end
    item.saveFlag=setPocket
    item.matches=matches
    item.tick=itemTick
    item.take=takeOut
    item.cleanup=function()
        if item.release and matches(item.release.h) then finishRelease(false,"unload") end
        if item.action then endAction(false) end
        unstage()
        if item.full and matches(item.cached) then
            N("OBJECT::DELETE_OBJECT","buf->",buffer.fromstring(item.cached))
        end
    end
    return item
end
local radio=makePickup({id=2,label="Portable stereo",model=vise.mm3_64("prop_am_stereo_02a"),
    key="portable_stereo_v1",audio=true,hand=vise.joaat("human_left_hand"),offset=-0.20})
local tea=makePickup({id=5,label="Iced tea",model="0xC168B8C3130DED4B", -- vise-validate: model-hash
    key="iced_tea_v1",tea=true,hash=387357683,kind=0xdd04d187,act=0x866a1a18,audio=false,hand=vise.joaat("human_right_hand"),offset=0.0})
local food=makePickup({id=6,label="Prairie Sandwich",model="0x2341CC5F2C66B43F", -- vise-validate: model-hash
    key="prairie_sandwich_v1",food=true,hash=1965064058,kind=0x9432a88b,act=0xdb11cd61,hand=vise.joaat("human_right_hand"),offset=0.15})
local function drink(id,label,key,hash)
    return makePickup({id=id,label=label,key=key,hash=hash,drink=true,kind=0xdd04d187,act=0x866a1a18})
end
local shake=drink(7,"Milkshake","drink_55baca9f_v1",0x55baca9f)
local root=drink(8,"Root beer","drink_8b9002ac_v1",0x8b9002ac)
local function duplicate(id,original,key)
    local copy=makePickup({id=id,label=original.label,key=key,hash=original.hash,kind=original.kind,
        act=original.act,model=original.model,tea=original.tea,food=original.food,drink=original.drink,alternate=original})
    return copy
end
local secondCup=duplicate(9,shake,"drink_55baca9f_second_v1")
local secondFood=duplicate(10,food,"prairie_sandwich_second_v1")
local secondRoot=duplicate(11,root,"drink_8b9002ac_second_v1")
local secondTea=duplicate(12,tea,"iced_tea_second_v1")
local chicken=makePickup({id=13,label="Reverse Chicken",model="0x76F39906EF87CB75", -- vise-validate: model-hash
    key="reverse_chicken_v1",food=true,hash=0xE1AD7349,kind=0x9432a88b,act=0xdb11cd61})
local soda=makePickup({id=14,label="Soda",model="0x61DBEAB8374EEFF6", -- vise-validate: model-hash
    key="pollo_drink_248761936_v1",drink=true,hash=248761936,kind=0xdd04d187,act=0x866a1a18})
local secondChicken=duplicate(15,chicken,"reverse_chicken_second_v1")
local secondSoda=duplicate(16,soda,"pollo_drink_248761936_second_v1")
local muffin=makePickup({id=17,label="Breakfast Muffin",model="0xB0A645CF7ED071F7", -- vise-validate: model-hash
    key="muffin_v1",food=true,hash=3575503153,kind=0x9432a88b,act=0xdb11cd61})
local cappuccino=makePickup({id=18,label="Cappuccino",model="0x3A704BD50B8631C6", -- vise-validate: model-hash
    key="cappuccino_v1",drink=true,hash=1306547587,kind=0xdd04d187,act=0x866a1a18})
local extra17=duplicate(19,muffin,"muffin_second_v1")
local extra18=duplicate(20,cappuccino,"cappuccino_second_v1")
local waffle=makePickup({id=21,label="Chicken Waffle",model="0x62072B9215A1E1E3", -- vise-validate: model-hash
    key="waffle_v1",food=true,hash=3462699087,kind=0x9432a88b,act=0xdb11cd61})
local juice=makePickup({id=22,label="Orange Juice",model="0x84FF53782D537D2D", -- vise-validate: model-hash
    key="juice_v1",drink=true,hash=2673566425,kind=0xdd04d187,act=0x866a1a18})
local extra21=duplicate(23,waffle,"waffle_second_v1")
local extra22=duplicate(24,juice,"juice_second_v1")
local bigDouble=makePickup({id=25,label="Big Ball",model="0x84569C3C656ED4E6", -- vise-validate: model-hash
    key="bigDouble_v1",food=true,hash=2046312992,kind=0x9432a88b,act=0xdb11cd61})
local marblesCup=makePickup({id=26,label="Marbles Soda",model="0x5AAE13EBA99D4CEB", -- vise-validate: model-hash
    key="marblesCup_v1",drink=true,hash=2591281397,kind=0xdd04d187,act=0x866a1a18})
local extra25=duplicate(27,bigDouble,"bigDouble_second_v1")
local extra26=duplicate(28,marblesCup,"marblesCup_second_v1")
local veganBig=makePickup({id=29,label="Vegan Big Ball",model="0x0D0E14ECECAABF67", -- vise-validate: model-hash
    key="veganBig_v1",hash=4038100543,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra29=duplicate(30,veganBig,"veganBig_second_v1")
local veganCup=makePickup({id=31,label="Marbles Shake",model="0x5AAE13EBA99D4CEB", -- vise-validate: model-hash
    key="veganCup_v1",hash=351338724,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra31=duplicate(32,veganCup,"veganCup_second_v1")
local cluckless=makePickup({id=33,label="Cluckless Wonder",model="0x73ED8132D592444C", -- vise-validate: model-hash
    key="cluckless_v1",hash=2732432626,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra33=duplicate(34,cluckless,"cluckless_second_v1")
local pwCup=makePickup({id=35,label="Peewees Soda",model="0xAEC03629CF03BBC8", -- vise-validate: model-hash
    key="pwCup_v1",hash=3795607570,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra35=duplicate(36,pwCup,"pwCup_second_v1")
local rebel=makePickup({id=37,label="Rebel Rooster",model="0x9ADE6A92049E9BAE", -- vise-validate: model-hash
    key="rebel_v1",hash=2198543720,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra37=duplicate(38,rebel,"rebel_second_v1")
local elusive=makePickup({id=39,label="Elusive Chicken",model="0xD4ADFC63BE1D5C7E", -- vise-validate: model-hash
    key="elusive_v1",hash=3754964253,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra39=duplicate(40,elusive,"elusive_second_v1")
local pwShake=makePickup({id=41,label="Peewees Shake",model="0xAEC03629CF03BBC8", -- vise-validate: model-hash
    key="pwShake_v1",hash=3205612673,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra41=duplicate(42,pwShake,"pwShake_second_v1")
local mrEnigma=makePickup({id=43,label="Mr Enigma Soda",model="0x9B5B77FB7775C216", -- vise-validate: model-hash
    key="mrEnigma_v1",hash=3092961558,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra43=duplicate(44,mrEnigma,"mrEnigma_second_v1")
local bsDouble=makePickup({id=45,label="Double Cheese",model="0x597F86A6AD50488F", -- vise-validate: model-hash
    key="bsDouble_v1",hash=4232714709,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra45=duplicate(46,bsDouble,"bsDouble_second_v1")
local bsCup=makePickup({id=47,label="BS Soda",model="0x140ADC79C25DD19F", -- vise-validate: model-hash
    key="bsCup_v1",hash=333751457,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra47=duplicate(48,bsCup,"bsCup_second_v1")
local bsChicken=makePickup({id=49,label="Chicken Sandwich",model="0xD4ADFC63BE1D5C7E", -- vise-validate: model-hash
    key="bsChicken_v1",hash=2676050106,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra49=duplicate(50,bsChicken,"bsChicken_second_v1")
local bsCupB=makePickup({id=51,label="BS Shake",model="0x140ADC79C25DD19F", -- vise-validate: model-hash
    key="bsCupB_v1",hash=1763794264,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra51=duplicate(52,bsCupB,"bsCupB_second_v1")
local tbTaco=makePickup({id=53,label="Taco Classico",model="0xF27A0CEBF2B5F502", -- vise-validate: model-hash
    key="tbTaco_v1",hash=4154765873,food=true,kind=0xe035c879,act=0x0c411a1e})
local extra53=duplicate(54,tbTaco,"tbTaco_second_v1")
local tbCup=makePickup({id=55,label="Taco Bomb Soda",model="0x89BB4CF7F674DA05", -- vise-validate: model-hash
    key="tbCup_v1",hash=376358754,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra55=duplicate(56,tbCup,"tbCup_second_v1")
local empanada=makePickup({id=57,label="Empanada",model="0x9D3FA4F83A30EC23", -- vise-validate: model-hash
    key="empanada_v1",hash=350973745,food=true,kind=0x19c81959,act=0})
local extra57=duplicate(58,empanada,"empanada_second_v1")
local slushie=makePickup({id=59,label="Slushie",model="0x89BB4CF7F674DA05", -- vise-validate: model-hash
    key="slushie_v1",hash=1586630083,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra59=duplicate(60,slushie,"slushie_second_v1")
local hankWaffle=makePickup({id=61,label="Breakfast Waffle",model="0x42104665702362B1", -- vise-validate: model-hash
    key="hankWaffle_v1",hash=2946081976,food=true,kind=0x9432a88b,act=0xdb11cd61})
local extra61=duplicate(62,hankWaffle,"hankWaffle_second_v1")
local hankCoffee=makePickup({id=63,label="Coffee",model="0x5E0D05F1FA64E09B", -- vise-validate: model-hash
    key="hankCoffee_v1",hash=1799717592,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra63=duplicate(64,hankCoffee,"hankCoffee_second_v1")
local hankShake=makePickup({id=65,label="Hank's Shake",model="0xDA1DC6433ADFF738", -- vise-validate: model-hash
    key="hankShake_v1",hash=953580078,drink=true,kind=0xdd04d187,act=0x866a1a18})
local extra65=duplicate(66,hankShake,"hankShake_second_v1")
local quads=makePickup({id=67,label="Quads Chips",model="0x54CFF44E6D195BED", -- vise-validate: model-hash
    key="quads_v1",hash=1882970651,food=true,kind=0,act=0xe3bf6c8a,explicitAction=true})
local apple=makePickup({id=68,label="Apple",model="0x69E30E7FA7364863", -- vise-validate: model-hash
    key="apple_v1",hash=1141309136,food=true,kind=0,act=2108475217,explicitAction=true})
local candybox=makePickup({id=69,label="Candybox",model="0xF111A56D59B9260A", -- vise-validate: model-hash
    key="candybox_v1",hash=1674809112,food=true,kind=0,act=vise.storage.get("candybox_action_v1") or 3015581143,explicitAction=true})
local meteorite=makePickup({id=70,label="Meteorite Bar",model="0x1867BC106B694783", -- vise-validate: model-hash
    key="meteorite_v1",hash=1838719650,food=true,kind=0,act=3015581143,explicitAction=true})
local fuelTank=makePickup({id=71,label="Fuel Tank",model="0x19974147931F8C1C", -- vise-validate: model-hash
    key="fuelTank_v1",hash=2442073720,food=true,kind=0,act=3015581143,explicitAction=true})
local throb=makePickup({id=72,label="Throb",model="0x0632982217EFE590", -- vise-validate: model-hash
    key="throb_v1",hash=3210408463,food=true,kind=0,act=3015581143,explicitAction=true})
local lavazas=makePickup({id=73,label="Lavazas",model="0x3D8CC59D3040AA0A", -- vise-validate: model-hash
    key="lavazas_pack_v1",hand=vise.joaat("human_left_hand"),offset=-0.20})
local lavazasBeer=makePickup({id=74,label="Lavazas Beer",model="0x4024D3AD38AE6F91", -- vise-validate: model-hash
    key="lavazasBeer_v1",hash=2830418298,drink=true,kind=0,act=1708404545,explicitAction=true})
local raineWater=makePickup({id=75,label="Raine Water",model="0x8007D21B0EA43A29", -- vise-validate: model-hash
    key="raineWater_v1",hash=3072082582,drink=true,kind=0,act=vise.storage.get("raineWater_action_v1") or 0,learnAction="raineWater_action_v1",explicitAction=true})
local cbdSoda=makePickup({id=76,label="CBD Soda",model="0xE370CBFD697A9F41", -- vise-validate: model-hash
    key="cbdSoda_v1",hash=658736386,drink=true,kind=0,act=vise.storage.get("cbdSoda_action_v1") or 0,learnAction="cbdSoda_action_v1",explicitAction=true})
local blitzGreen=makePickup({id=77,label="Blitz Green",model="0xAD6934FC68B478ED", -- vise-validate: model-hash
    key="blitzGreen_v1",hash=4077504315,drink=true,kind=0,act=vise.storage.get("blitzGreen_action_v1") or 0,learnAction="blitzGreen_action_v1",explicitAction=true})
local blitzBerry=makePickup({id=78,label="Blitz Berry",model="0x5B1FE133B841CA87", -- vise-validate: model-hash
    key="blitzBerry_v1",hash=88599479,drink=true,kind=0,act=vise.storage.get("blitzBerry_action_v1") or 0,learnAction="blitzBerry_action_v1",explicitAction=true})
local sprunkFuel=makePickup({id=79,label="Sprunk Fuel",model="0x41DA059CD58CCB42", -- vise-validate: model-hash
    key="sprunkFuel_v1",hash=714102766,drink=true,kind=0,act=vise.storage.get("sprunkFuel_action_v1") or 0,learnAction="sprunkFuel_action_v1",explicitAction=true})
local storeCoffee=makePickup({id=80,label="Coffee",model="0x5E0D05F1FA64E09B", -- vise-validate: model-hash
    key="storeCoffee_v1",hash=4143552740,drink=true,kind=0,act=vise.storage.get("storeCoffee_action_v1") or 0,learnAction="storeCoffee_action_v1",explicitAction=true})
local storeDog=makePickup({id=87,label="Hot Dog",model="0xEE442765FB725D3E", -- vise-validate: model-hash
    key="storeDog_v1",hash=1489523240,food=true,kind=0,act=3675376993,explicitAction=true})
local storeBurger=makePickup({id=88,label="Cheeseburger",model="0x597F86A6AD50488F", -- vise-validate: model-hash
    key="storeBurger_v1",hash=3511615823,food=true,kind=0,act=vise.storage.get("storeBurger_action_v1") or 0,learnAction="storeBurger_action_v1",explicitAction=true})
local glazedDonut=makePickup({id=89,label="Glazed Donut",model="0xE1AAF843738BB8ED", -- vise-validate: model-hash
    key="glazedDonut_v1",hash=3935613754,food=true,kind=0,act=1513946239,explicitAction=true})
local flamingOs=makePickup({id=90,label="Flaming O's",model="0x0819AF5D6B47C29C", -- vise-validate: model-hash
    key="flamingOs_v1",hash=1390540048,food=true,kind=0,act=3820973194,explicitAction=true})
local patriotPack=makePickup({id=91,label="Patriot 6-Pack",model="0x713DFFDBD28C6457", -- vise-validate: model-hash
    key="patriot_pack_v1",hand=vise.joaat("human_left_hand"),offset=-0.20})
local patriotBeer=makePickup({id=92,label="Patriot Beer",model="0x2A96DD16C7BC27D2", -- vise-validate: model-hash
    key="patriotBeer_v1",hash=2591377981,drink=true,kind=0,act=1708404545,explicitAction=true})
local barrachoPack=makePickup({id=93,label="Barracho 6-Pack",model="0x030CD939F646B510", -- vise-validate: model-hash
    key="barracho_pack_v1",hand=vise.joaat("human_left_hand"),offset=-0.20})
local barrachoBeer=makePickup({id=94,label="Barracho Beer",model="0x1450EA743A5583A9", -- vise-validate: model-hash
    key="barrachoBeer_v1",hash=2033633637,drink=true,kind=0,act=1708404545,explicitAction=true})
local pindayhoPack=makePickup({id=95,label="Pindayho 6-Pack",model="0x5092E3E54EBB2372", -- vise-validate: model-hash
    key="pindayho_pack_v1",hand=vise.joaat("human_left_hand"),offset=-0.20})
local pindayhoBeer=makePickup({id=96,label="Pindayho Beer",model="0x9636C37B92D8F2B4", -- vise-validate: model-hash
    key="pindayhoBeer_v1",hash=2193952628,drink=true,kind=0,act=1708404545,explicitAction=true})
local chihuahuaDog=makePickup({id=207,label="Chihuahua Dog",model="0xEE442765FB725D3E", -- vise-validate: model-hash
    key="chihuahuaDog_v1",hash=3314720787,food=true,kind=0,act=3781547559,explicitAction=true})
items={radio,lavazas,patriotPack,pindayhoPack,pindayhoBeer,barrachoPack,barrachoBeer,tea,food,patriotBeer,flamingOs,glazedDonut,storeDog,chihuahuaDog,storeBurger,storeCoffee,sprunkFuel,blitzBerry,blitzGreen,cbdSoda,raineWater,lavazasBeer,throb,fuelTank,candybox,meteorite,apple,quads,shake,root,secondCup,secondFood,secondRoot,secondTea,chicken,soda,secondChicken,secondSoda,muffin,cappuccino,extra17,extra18,waffle,juice,extra21,extra22,bigDouble,marblesCup,extra25,extra26,veganBig,extra29,veganCup,extra31,cluckless,extra33,pwCup,extra35,rebel,extra37,elusive,extra39,pwShake,extra41,mrEnigma,extra43,bsDouble,extra45,bsCup,extra47,bsChicken,extra49,bsCupB,extra51,tbTaco,extra53,tbCup,extra55,empanada,extra57,slushie,extra59,hankWaffle,extra61,hankCoffee,extra63,hankShake,extra65}
-- Names are shared by duplicate slots. Portions are saved per slot.
local catalog={
    [chihuahuaDog]={"Hot Dog","Chihuahua Hotdogs"},
    [pindayhoPack]={"Pindayho Beer 6-Pack","Grocery store"},
    [pindayhoBeer]={"Pindayho Beer","Grocery store"},
    [barrachoPack]={"Barracho Beer 6-Pack","Grocery store"},
    [barrachoBeer]={"Barracho Beer","Grocery store"},
    [patriotPack]={"Patriot Beer 6-Pack","Grocery store"},
    [patriotBeer]={"Patriot Beer","Grocery store"},
    [flamingOs]={"Flaming O's Chili Chips","Grocery store"},
    [glazedDonut]={"Glazed Donut","Grocery store"},
    [storeDog]={"Hot Dog","Grocery store"},
    [storeBurger]={"Cheeseburger","Grocery store"},
    [storeCoffee]={"Coffee","Grocery store"},
    [sprunkFuel]={"Sprunk Fuel Soda","Grocery store"},
    [blitzBerry]={"Blitz Berry Smoothie","Grocery store"},
    [blitzGreen]={"Blitz Green Smoothie","Grocery store"},
    [cbdSoda]={"CBD Soda","Grocery store"},
    [raineWater]={"Rain\195\169 Water","Grocery store"},
    [lavazasBeer]={"Lavazas Beer","Lavazas Beer 6-Pack"},
    [throb]={"Throb Protein Bar","Grocery store"},
    [fuelTank]={"Fuel Tank Protein Bar","Grocery store"},
    [candybox]={"Candybox Milk Chocolate","Grocery store"},
    [meteorite]={"Meteorite Bar","Grocery store"},
    [apple]={"Apple","Grocery store"},
    [quads]={"Quads Chips","Grocery store"},
    [hankShake]={"Milkshake","Hank's Waffles"},
    [hankWaffle]={"Breakfast Waffle Sandwich","Hank's Waffles"},
    [hankCoffee]={"Coffee","Hank's Waffles"},
    [empanada]={"Empanada","Taco Bomb"},
    [slushie]={"Slushie","Taco Bomb"},
    [tbTaco]={"Taco Classico","Taco Bomb"},
    [tbCup]={"Soda","Taco Bomb"},
    [bsChicken]={"Chicken Sandwich","Burger Shot"},
    [bsCupB]={"Milkshake","Burger Shot"},
    [bsDouble]={"Double Cheeseburger","Burger Shot"},
    [bsCup]={"Soda","Burger Shot"},
    [lavazas]={"Lavazas Beer 6-Pack","Grocery store"},
    [radio]={"Portable Stereo","World pickup"},
    [tea]={"Iced Tea","Pollo Diablo"},
    [food]={"Prairie Sandwich","Chacey's"},
    [shake]={"Milkshake","Chacey's"},
    [root]={"Root Beer","Chacey's"},
    [chicken]={"Reverse Chicken Sandwich","Pollo Diablo"},
    [soda]={"Soda","Pollo Diablo"},
    [muffin]={"Breakfast Muffin","Frank's Waffles"},
    [cappuccino]={"Cappuccino","Frank's Waffles"},
    [waffle]={"Chicken Waffle Sandwich","Frank's Waffles"},
    [juice]={"Orange Juice","Frank's Waffles"},
    [bigDouble]={"Big Ball (Regular / Double)","Marbles"},
    [marblesCup]={"Soda","Marbles"},
    [veganBig]={"Vegan Big Ball","Marbles"},
    [veganCup]={"Milkshake","Marbles"},
    [cluckless]={"Cluckless Wonder","Peewees"},
    [pwCup]={"Soda","Peewees"},
    [rebel]={"Rebel Rooster","Peewees"},
    [elusive]={"Elusive Chicken Sandwich","Peewees"},
    [pwShake]={"Milkshake","Peewees"},
    [mrEnigma]={"Mr Enigma Soda","Peewees"},
}
local byId=Stack.views
-- Dispenser IDs come from the menu. Learn the actual cup and action on first storage.
do
    local function addSoda(id,name,label,full,hash,tint,mark)
        local key="fountain_"..name
        local it=makePickup({id=id,label=label,key=key.."_v1",hash=hash,drink=true,kind=0,
            model=vise.storage.get(key.."_model_v1"),learnModel=key.."_model_v1",
            act=vise.storage.get(key.."_action_v1") or 0,learnAction=key.."_action_v1",explicitAction=true})
        it.icon=function(x,y)
            Draw.rect(x+14,y+13,24,32,tint)
            Draw.rect(x+12,y+10,28,4,paper)
            Draw.rect(x+29,y+3,3,7,tint)
            textAt(mark,x+26,y+22,21,paper,true,"center")
        end
        catalog[it]={full,"Soda dispenser"}
        table.insert(items,it)
    end
    -- Keep canned drinks separate from fountain cups and grid view IDs 101-125.
    local function addCan(id,name,label,full,hash,tint,mark,inkColor)
        local key="can_"..name
        local it=makePickup({id=id,label=label,key=key.."_v1",hash=hash,drink=true,kind=0,
            model=vise.storage.get(key.."_model_v1"),learnModel=key.."_model_v1",
            act=vise.storage.get(key.."_action_v1") or 0,learnAction=key.."_action_v1",explicitAction=true})
        it.icon=function(x,y)
            Draw.rect(x+15,y+6,22,40,{204,212,220,1})
            Draw.rect(x+13,y+9,26,34,tint)
            Draw.rect(x+15,y+10,3,32,{255,255,255,0.2})
            Draw.rect(x+35,y+9,4,34,{0,0,0,0.16})
            textAt(mark,x+26,y+20,21,inkColor or paper,true,"center")
        end
        catalog[it]={full,"Grocery store (can)"}
        table.insert(items,it)
    end
    addCan(201,"sprunk","Sprunk","Sprunk Soda",1695770197,{24,146,69,1},"S")
    addCan(202,"ecola","eCola","eCola Soda",1417528618,{204,35,46,1},"e")
    addCan(203,"mrEnigma","Mr Enigma","Mr Enigma Soda",937495537,{132,33,69,1},"?")
    addCan(204,"ecolaLite","eCola Lite","eCola Lite Soda",3312343957,{222,224,230,1},"eL",{175,23,42,1})
    addCan(205,"fizzazz","Fizzazz","Fizzazz Soda",441864412,{14,157,175,1},"F")
    addCan(206,"sprunkLight","Sprunk Light","Sprunk Light Soda",739898467,{180,229,182,1},"SL",{16,91,52,1})
    addSoda(81,"ecola","eCola","eCola Soda",2227253375,{212,43,51,1},"e")
    addSoda(82,"ecolaIce","eCola Ice","eCola Ice Cream Soda",2877718001,{226,121,88,1},"IC")
    addSoda(83,"mrEnigmaTap","Mr Enigma","Mr Enigma Soda",1960906919,{127,36,65,1},"?")
    addSoda(84,"sprunkTap","Sprunk","Sprunk Soda",3866391524,{34,164,76,1},"S")
    addSoda(85,"sprunkLight","Sprunk Light","Sprunk Light Soda",3283431014,{85,184,147,1},"SL")
    addSoda(86,"junkTap","Junk","Junk Soda",2571884924,{52,61,89,1},"J")
end
for _,it in items do
    if not it.hash then byId[it.id]=it end
    local entry=catalog[it.alternate or it]
    it.fullName=if entry then entry[1] else it.label
    it.source=if entry then entry[2] else "Unknown source" 
    if it.hash then knownFood[it.hash]=true end
end
items=Stack.init(items,radio)
local function hasPrompt()
    for _,it in items do if it.prompt then return true end end
    return false
end
local function contents()
    local list={}
    for _,obj in Stack.objects do if obj.full then table.insert(list,obj) end end
    for i=101,125 do
        if byId[i] then table.insert(list,byId[i]) end
    end
    return list
end
local function busyPickup()
    for _,item in items do
        if item.dropPending or item.action or item.wait or item.verifyAt or item.handoff then return item end
    end
end
local function teaIcon(x,y,tint)
    tint=tint or {205,106,38,1}
    Draw.line(x+25,y+15,x+31,y+2,3,sea)
    Draw.line(x+31,y+2,x+39,y+2,3,sea)
    Draw.rect(x+11,y+14,30,12,paper)
    Draw.rect(x+13,y+26,26,10,paper)
    Draw.rect(x+15,y+36,22,8,paper)
    Draw.rect(x+13,y+17,26,9,tint)
    Draw.rect(x+15,y+25,22,10,tint)
    Draw.rect(x+17,y+34,18,8,tint)
    Draw.rect(x+8,y+11,36,4,sea)
    Draw.shape("circle",x+20,y+22,12,12,gold)
    Draw.shape("circle",x+22,y+24,8,8,paper)
end
local function radioIcon(x,y)
    Draw.line(x+14,y+13,x+14,y+7,3,muted)
    Draw.line(x+14,y+7,x+38,y+7,3,muted)
    Draw.line(x+38,y+7,x+38,y+13,3,muted)
    Draw.round_rect(x,y+12,52,32,5,paper)
    Draw.round_rect(x+2,y+14,48,28,4,ink)
    for _,a in {5,30} do
        Draw.shape("circle",x+a,y+21,17,17,muted)
        Draw.shape("circle",x+a+2,y+23,13,13,ink)
        Draw.shape("circle",x+a+6,y+27,5,5,sea)
    end
    Draw.rect(x+10,y+16,32,2,gold)
end

radio.icon=radioIcon
patriotPack.icon=function(x,y)
    for _,a in {8,21,34} do
        Draw.rect(x+a+2,y+7,7,12,{117,64,28,1})
        Draw.rect(x+a+1,y+6,9,3,paper)
        Draw.round_rect(x+a,y+15,11,20,3,{91,47,24,1})
    end
    Draw.rect(x+5,y+22,42,22,{32,69,123,1})
    Draw.rect(x+5,y+22,42,2,paper)
    Draw.rect(x+5,y+40,42,4,{195,45,49,1})
    textAt("6",x+26,y+25,22,paper,true,"center")
end
patriotBeer.icon=function(x,y)
    Draw.rect(x+21,y+6,10,16,{136,73,30,1})
    Draw.rect(x+20,y+4,12,4,paper)
    Draw.round_rect(x+15,y+16,22,32,5,{99,52,24,1})
    Draw.rect(x+16,y+22,20,19,paper)
    Draw.rect(x+16,y+24,20,14,{32,69,123,1})
    Draw.rect(x+16,y+38,20,3,{195,45,49,1})
    textAt("P",x+26,y+25,20,paper,true,"center")
end
barrachoPack.icon=function(x,y)
    for _,a in {8,21,34} do
        Draw.rect(x+a+2,y+7,7,12,{117,64,28,1})
        Draw.rect(x+a+1,y+6,9,3,paper)
        Draw.round_rect(x+a,y+15,11,20,3,{91,47,24,1})
    end
    Draw.rect(x+5,y+22,42,22,{134,44,32,1})
    Draw.rect(x+5,y+22,42,2,paper)
    Draw.rect(x+5,y+40,42,4,{245,180,51,1})
    textAt("6",x+26,y+25,22,paper,true,"center")
end
barrachoBeer.icon=function(x,y)
    Draw.rect(x+21,y+6,10,16,{136,73,30,1})
    Draw.rect(x+20,y+4,12,4,paper)
    Draw.round_rect(x+15,y+16,22,32,5,{99,52,24,1})
    Draw.rect(x+16,y+22,20,19,paper)
    Draw.rect(x+16,y+24,20,14,{134,44,32,1})
    Draw.rect(x+16,y+38,20,3,{245,180,51,1})
    textAt("B",x+26,y+25,20,paper,true,"center")
end
pindayhoPack.icon=function(x,y)
    for _,a in {8,21,34} do
        Draw.rect(x+a+2,y+7,7,12,{117,64,28,1})
        Draw.rect(x+a+1,y+6,9,3,paper)
        Draw.round_rect(x+a,y+15,11,20,3,{91,47,24,1})
    end
    Draw.rect(x+5,y+22,42,22,{22,119,100,1})
    Draw.rect(x+5,y+22,42,2,paper)
    Draw.rect(x+5,y+40,42,4,{241,176,49,1})
    textAt("6",x+26,y+25,22,paper,true,"center")
end
pindayhoBeer.icon=function(x,y)
    Draw.rect(x+21,y+6,10,16,{136,73,30,1})
    Draw.rect(x+20,y+4,12,4,paper)
    Draw.round_rect(x+15,y+16,22,32,5,{99,52,24,1})
    Draw.rect(x+16,y+22,20,19,paper)
    Draw.rect(x+16,y+24,20,14,{22,119,100,1})
    Draw.rect(x+16,y+38,20,3,{241,176,49,1})
    textAt("P",x+26,y+25,20,paper,true,"center")
end
lavazas.icon=function(x,y)
    for _,dx in {8,21,34} do
        Draw.round_rect(x+dx+2,y+7,7,18,2,{48,118,65,1})
        Draw.rect(x+dx+1,y+6,9,3,gold)
        Draw.round_rect(x+dx,y+15,11,22,4,{29,95,58,1})
    end
    Draw.round_rect(x+5,y+22,42,22,3,{210,53,43,1})
    Draw.rect(x+5,y+23,42,3,gold)
    textAt("6",x+26,y+26,24,paper,true,"center")
end
tea.icon=teaIcon
shake.icon=function(x,y) teaIcon(x,y,{245,158,192,1}) end
secondCup.icon=teaIcon
root.icon=function(x,y) teaIcon(x,y,{119,58,27,1}) end
food.icon=function(x,y)
    Draw.round_rect(x+4,y+6,44,19,9,gold)
    Draw.rect(x+4,y+16,44,8,gold)
    for _,a in {13,24,34} do Draw.rect(x+a,y+12,3,2,paper) end
    Draw.rect(x+2,y+22,48,4,{130,211,97,1})
    Draw.rect(x+4,y+26,44,4,{241,94,63,1})
    Draw.rect(x+3,y+30,46,7,{151,69,34,1})
    Draw.rect(x+5,y+37,42,6,gold)
end
chicken.icon=function(x,y)
    food.icon(x,y)
    Draw.round_rect(x+2,y+29,48,9,4,{224,136,54,1})
    for _,a in {9,20,34} do Draw.rect(x+a,y+31,4,3,gold) end
end
soda.icon=function(x,y) teaIcon(x,y,{49,167,197,1}) end
muffin.icon=function(x,y)
    local bun={237,185,110,1}
    Draw.round_rect(x+5,y+7,42,13,6,bun)
    Draw.rect(x+6,y+20,40,5,paper)
    Draw.rect(x+3,y+25,46,5,gold)
    Draw.rect(x+5,y+30,42,6,{158,75,43,1})
    Draw.round_rect(x+5,y+36,42,7,3,bun)
end
cappuccino.icon=function(x,y)
    Draw.rect(x+11,y+12,30,16,paper)
    Draw.rect(x+14,y+28,24,16,paper)
    Draw.rect(x+11,y+19,30,16,{175,99,53,1})
    Draw.rect(x+8,y+8,36,6,muted)
    Draw.shape("circle",x+21,y+22,10,10,gold)
end
waffle.icon=function(x,y)
    Draw.round_rect(x+4,y+29,44,13,4,gold)
    Draw.round_rect(x+1,y+22,50,12,5,{173,81,35,1})
    Draw.round_rect(x+4,y+5,44,21,5,gold)
    for i=0,3 do
        for j=0,1 do Draw.rect(x+9+9*i,y+9+8*j,6,5,{183,100,31,1}) end
    end
end
juice.icon=function(x,y) teaIcon(x,y,{255,153,15,1}) end
bigDouble.icon=function(x,y)
    food.icon(x,y)
    Draw.rect(x+3,y+22,46,5,{125,64,33,1})
    Draw.rect(x+5,y+27,42,3,gold)
end
marblesCup.icon=function(x,y) teaIcon(x,y,{66,136,224,1}) end
veganBig.icon=function(x,y)
    food.icon(x,y)
    Draw.rect(x+2,y+29,48,8,{78,148,65,1})
end
veganCup.icon=function(x,y) teaIcon(x,y,{248,161,182,1}) end
cluckless.icon=function(x,y)
    chicken.icon(x,y)
    Draw.rect(x+3,y+22,46,5,{115,197,88,1})
end
pwCup.icon=function(x,y) teaIcon(x,y,{210,58,56,1}) end
rebel.icon=function(x,y)
    chicken.icon(x,y)
    Draw.rect(x+3,y+22,46,5,{235,66,48,1})
end
elusive.icon=function(x,y)
    chicken.icon(x,y)
    Draw.rect(x+3,y+22,46,5,{165,101,209,1})
end
pwShake.icon=function(x,y) teaIcon(x,y,{247,168,190,1}) end
mrEnigma.icon=function(x,y)
    teaIcon(x,y,{132,78,185,1})
    Draw.rect(x+11,y+10,30,4,gold)
end
bsDouble.icon=function(x,y)
    bigDouble.icon(x,y)
    Draw.rect(x+3,y+26,46,3,gold)
    Draw.rect(x+12,y+28,7,5,gold)
end
bsCup.icon=function(x,y) teaIcon(x,y,{216,56,46,1}) end
bsChicken.icon=chicken.icon
bsCupB.icon=function(x,y) teaIcon(x,y,{246,158,188,1}) end
tbTaco.icon=function(x,y)
    Draw.round_rect(x+1,y+10,49,28,12,{113,181,70,1})
    Draw.round_rect(x+3,y+14,46,24,10,{155,74,40,1})
    for _,a in {9,20,33} do Draw.rect(x+a,y+13,5,6,{241,72,48,1}) end
    Draw.round_rect(x+3,y+18,47,24,11,gold)
    Draw.rect(x+3,y+32,47,9,gold)
    for _,a in {10,23,36} do Draw.rect(x+a,y+29,3,3,{218,130,36,1}) end
end
tbCup.icon=function(x,y) teaIcon(x,y,{196,56,46,1}) end
empanada.icon=function(x,y)
    Draw.round_rect(x+3,y+10,46,29,14,{198,109,38,1})
    Draw.round_rect(x+4,y+12,44,23,11,gold)
    Draw.rect(x+3,y+28,46,10,gold)
    for i=0,6 do Draw.rect(x+5+i*6,y+34,4,5,{218,131,43,1}) end
end
slushie.icon=function(x,y)
    teaIcon(x,y,{92,115,235,1})
    Draw.round_rect(x+11,y+6,30,7,3,{146,191,255,1})
end
hankWaffle.icon=function(x,y)
    waffle.icon(x,y)
    Draw.rect(x+3,y+25,46,5,paper)
    Draw.rect(x+9,y+29,34,3,gold)
end
hankCoffee.icon=function(x,y)
    cappuccino.icon(x,y)
    Draw.rect(x+11,y+19,30,16,{112,66,42,1})
    Draw.shape("circle",x+21,y+22,10,10,paper)
end
hankShake.icon=function(x,y) teaIcon(x,y,{237,158,130,1}) end
flamingOs.icon=function(x,y)
    local chili={191,37,28,1}
    Draw.rect(x+10,y+5,32,36,{91,26,37,1})
    for _,a in {3,39} do Draw.rect(x+8,y+a,36,5,chili) end
    for _,a in {7,39} do Draw.rect(x+9,y+a,34,1,gold) end
    Draw.rect(x+16,y+18,20,16,chili)
    Draw.rect(x+18,y+13,5,9,chili)
    Draw.rect(x+25,y+10,5,10,chili)
    Draw.rect(x+32,y+15,3,7,chili)
    for i=-8,8,2 do
        local w=math.floor(math.sqrt(81-i*i))
        local gap=math.ceil(math.sqrt(math.max(0,25-i*i)))
        for _,a in {26-w,26+gap} do Draw.rect(x+a,y+25+i,w-gap,2,gold) end
    end
end
quads.icon=function(x,y)
    local red={199,57,51,1}
    Draw.round_rect(x+10,y+5,32,36,5,red)
    for _,a in {3,39} do Draw.rect(x+8,y+a,36,5,gold) end
    Draw.shape("circle",x+15,y+12,22,22,gold)
    Draw.shape("circle",x+20,y+17,12,12,red)
    Draw.line(x+28,y+26,x+36,y+34,4,paper)
end
apple.icon=function(x,y)
    local red={238,60,67,1}
    Draw.line(x+25,y+17,x+23,y+5,4,{155,98,50,1})
    Draw.round_rect(x+27,y+4,13,7,3,{126,204,82,1})
    for _,a in {6,21} do
        Draw.shape("circle",x+a,y+12,25,25,red)
        Draw.shape("circle",x+a+3,y+22,21,21,red)
    end
    Draw.shape("circle",x+13,y+17,6,6,{255,182,154,1})
end
candybox.icon=function(x,y)
    Draw.rect(x+11,y+3,30,40,{85,41,29,1})
    for _,a in {13,22,31} do
        Draw.rect(x+a,y+5,8,10,{151,79,46,1})
        Draw.rect(x+a+1,y+5,6,2,{202,123,76,1})
    end
    Draw.rect(x+10,y+16,32,28,{176,36,55,1})
    Draw.rect(x+10,y+19,32,19,{206,49,66,1})
    Draw.rect(x+10,y+16,32,3,paper)
    Draw.rect(x+10,y+19,6,3,{191,199,210,1})
    Draw.rect(x+10,y+39,32,2,gold)
    textAt("CB",x+26,y+23,22,paper,true,"center")
end
do
    local function wrapper(x,y,mark,trim,base)
        -- Narrow crimped ends with a folded seam on each side.
        Draw.rect(x+2,y+15,48,20,trim)
        for _,a in {3,5,46,48} do
            Draw.rect(x+a,y+16,1,18,{0,0,0,0.28})
        end
        Draw.rect(x+7,y+12,38,26,trim)
        Draw.rect(x+7,y+15,38,20,base)
        Draw.rect(x+8,y+12,36,1,{255,255,255,0.4})
        Draw.rect(x+7,y+36,38,2,{0,0,0,0.24})
        Draw.rect(x+8,y+15,36,3,{255,255,255,0.09})
        if mark=="M" then
            for i=0,3 do
                Draw.rect(x+9+2*i,y+30-i,3,2,gold)
                Draw.rect(x+34+2*i,y+21-i,3,2,gold)
            end
        end
        textAt(mark,x+26,y+18,22,paper,true,"center")
    end
    fuelTank.icon=function(x,y) wrapper(x,y,"FT",{243,137,29,1},{35,40,49,1}) end
    throb.icon=function(x,y) wrapper(x,y,"TH",{218,48,61,1},{42,34,43,1}) end
    meteorite.icon=function(x,y) wrapper(x,y,"M",{237,96,44,1},{98,42,34,1}) end
end
lavazasBeer.icon=function(x,y)
    Draw.round_rect(x+21,y+5,10,19,3,{123,67,29,1})
    Draw.rect(x+20,y+4,12,4,gold)
    Draw.round_rect(x+15,y+16,22,32,6,{113,56,25,1})
    Draw.rect(x+16,y+24,20,16,paper)
    textAt("L",x+26,y+25,21,{184,40,41,1},true,"center")
end
raineWater.icon=function(x,y)
    Draw.rect(x+20,y+4,12,9,{48,121,209,1})
    Draw.round_rect(x+15,y+12,22,36,5,{153,218,248,1})
    Draw.rect(x+15,y+23,22,15,{41,112,189,1})
    textAt("R",x+26,y+25,20,paper,true,"center")
end
cbdSoda.icon=function(x,y)
    Draw.rect(x+14,y+8,24,38,paper)
    Draw.rect(x+13,y+11,26,32,{29,121,87,1})
    textAt("CBD",x+26,y+22,16,paper,true,"center")
end
blitzGreen.icon=function(x,y)
    Draw.rect(x+20,y+4,12,10,paper)
    Draw.round_rect(x+13,y+12,26,36,6,{65,151,53,1})
    Draw.rect(x+13,y+22,26,16,paper)
    textAt("B",x+26,y+24,21,{65,151,53,1},true,"center")
end
blitzBerry.icon=function(x,y)
    Draw.rect(x+20,y+4,12,10,paper)
    Draw.round_rect(x+13,y+12,26,36,6,{172,44,106,1})
    Draw.rect(x+13,y+22,26,16,paper)
    textAt("B",x+26,y+24,21,{172,44,106,1},true,"center")
end
sprunkFuel.icon=function(x,y)
    Draw.rect(x+14,y+7,24,40,paper)
    Draw.rect(x+13,y+10,26,34,{17,74,51,1})
    Draw.line(x+16,y+38,x+36,y+16,4,{168,234,61,1})
    textAt("S",x+26,y+20,23,paper,true,"center")
end
storeCoffee.icon=function(x,y)
    hankCoffee.icon(x,y)
end
glazedDonut.icon=function(x,y)
    local function ring(cy,r,hole,color)
        for dy=-r,r,2 do
            local w=math.floor(math.sqrt(r*r-dy*dy)+0.5)
            if math.abs(dy)<hole then
                local gap=math.ceil(math.sqrt(hole*hole-dy*dy))
                Draw.rect(x+26-w,y+cy+dy,w-gap,2,color)
                Draw.rect(x+26+gap,y+cy+dy,w-gap,2,color)
            elseif w>0 then
                Draw.rect(x+26-w,y+cy+dy,2*w,2,color)
            end
        end
    end
    ring(26,21,6,{199,110,43,1})
    ring(23,20,7,{247,181,99,1})
    Draw.rect(x+14,y+12,6,2,paper)
    Draw.rect(x+19,y+10,8,2,paper)
    Draw.rect(x+34,y+29,4,2,paper)
end
storeDog.icon=function(x,y)
    Draw.round_rect(x+3,y+13,46,26,10,{241,157,61,1})
    Draw.round_rect(x+1,y+20,50,12,6,{177,56,35,1})
    for i=0,3 do
        Draw.line(x+6+i*10,y+28,x+11+i*10,y+23,2,gold)
        Draw.line(x+11+i*10,y+23,x+16+i*10,y+28,2,gold)
    end
end
chihuahuaDog.icon=function(x,y)
    storeDog.icon(x,y)
    Draw.rect(x+10,y+36,32,4,paper)
    for i=0,3 do Draw.rect(x+10+i*8,y+36,4,4,{206,44,41,1}) end
end
storeBurger.icon=function(x,y)
    Draw.round_rect(x+5,y+10,42,22,10,{247,170,68,1})
    Draw.rect(x+5,y+32,42,7,gold)
    Draw.rect(x+4,y+26,44,7,{102,52,30,1})
    Draw.rect(x+4,y+23,44,4,{255,220,66,1})
    Draw.rect(x+12,y+26,8,4,{255,220,66,1})
end
for _,it in items do if it.alternate then it.icon=it.alternate.icon end end
-- Panel-only commands, replayed in order so rounded fills sit behind icons and text.
local Canvas={frame=nil,building=nil}
local function queue(kind,x,y,w,h,c,r)
    table.insert(Canvas.building,{kind,x,y,w,h,c,r})
end
function Canvas.rect(x,y,w,h,c) queue("box",x,y,w,h,c,0) end
function Canvas.round_rect(x,y,w,h,r,c) queue("box",x,y,w,h,c,r) end
function Canvas.shape(_,x,y,w,h,c) queue("box",x,y,w,h,c,math.min(w,h)/2) end
function Canvas.line(x,y,x2,y2,t,c) queue("line",x,y,x2,y2,c,t) end
function Canvas.text(s,x,y,o)
    queue("text",x,y,tostring(s),o.align,o.color,o.size)
end
local function renderPanel()
    local frame=Canvas.frame
    if not opened or not frame then return end
    local ui=vise.ui
    local vw,vh=ui.viewport_size()
    if vw<=0 or vh<=0 then return end
    local k=math.min(1.02*vh/1080,0.94*vw/frame.w)
    local ox,oy=(vw-frame.w*k)/2,(vh-frame.h*k)/2
    for _,q in ipairs(frame) do
        local kind,x,y,a,b,c,r=q[1],ox+q[2]*k,oy+q[3]*k,q[4],q[5],q[6],q[7]
        local red,green,blue,alpha=c[1]/255,c[2]/255,c[3]/255,c[4] or 1
        if kind=="box" then
            ui.draw_rect(x,y,a*k,b*k,red,green,blue,alpha,r*k)
        elseif kind=="line" then
            ui.draw_line(x,y,ox+a*k,oy+b*k,red,green,blue,alpha,r*k)
        else
            local tw,th=ui.measure_text(a,Canvas.font)
            if b=="center" then x-=tw/2 elseif b=="right" then x-=tw end
            ui.draw_text(math.floor(x+0.5),math.floor(y+(r*k-th)/2+0.5),a,red,green,blue,alpha,Canvas.font)
        end
    end
end
if vise.ui and vise.ui.on_hud and vise.ui.measure_text and vise.ui.draw_line then
    Canvas.ready=pcall(vise.ui.on_hud,function()
        if Canvas.font and not Canvas.fontTest then
            Canvas.fontTest=true
            local ok,w,h=pcall(vise.ui.measure_text,"Pindayho 6-Pack",Canvas.font)
            if ok then log("panel font measurement "..tostring(w).."x"..tostring(h)) end
        end
        if not Canvas.ready or not Canvas.frame or not opened then return end
        local ok,err=pcall(renderPanel)
        if not ok then
            Canvas.ready=false
            log("panel fallback: "..tostring(err))
        elseif not Canvas.checked then
            Canvas.checked=true
            log("rounded inventory drawn")
        end
    end)
end
local function layoutPanel(now)
    local w,h=604,712
    local x,y=0,0
    if Draw~=Canvas then
        local canvasH=Draw.height()
        if Draw.backend()=="overlay" and vise.ui.viewport_size then
            local ok,vw,vh=pcall(vise.ui.viewport_size)
            if ok and type(vw)=="number" and type(vh)=="number" and vw>0 and vh>0 then
                canvasH=vh*Draw.width()/vw
            end
        end
        x,y=(Draw.width()-w)/2,(canvasH-h)/2
    end
    local function box(a,b,width,height,r,c)
        Draw.round_rect(x+a,y+b,width,height,r,c)
    end
    local function txt(v,a,b,size,c,bold,align)
        textAt(v,x+a,y+b,size,c,bold,align)
    end
    local grid=contents()
    local waiting=false
    for _,it in items do if it.wait then waiting=true break end end
    box(0,5,w,h,17,{0,0,0,0.25})
    box(0,0,w,h,16,{13,19,32,0.985})
    box(18,16,38,28,8,sea)
    txt("JX",37,23,28,ink,true,"center")
    txt("BIG POCKETS",68,22,30,paper,true)
    box(w-123,16,105,28,8,{28,42,56,1})
    txt(if waiting then "PLACING..." else tostring(#grid).." / 25 SLOTS",w-70.5,23,26,sea,true,"center")
    box(18,55,568,3,1.5,{42,55,72,1})
    if #grid>0 then box(18,55,568*#grid/25,3,1.5,sea) end
    for slot=1,25 do
        local a=18+((slot-1)%5)*115
        local b=70+math.floor((slot-1)/5)*80
        local it=grid[slot]
        local focus=it and selected==it.id
        if focus then box(a,b,108,73,10,sea) end
        local inset=if focus then 2 else 0
        local tint=if focus then {21,59,65,1} elseif it then {34,45,62,1} else {23,32,46,1}
        box(a+inset,b+inset,108-2*inset,73-2*inset,10-inset,tint)
        if it then
            it.icon(x+a+28,y+b+2)
            if it.qty and it.qty>1 then
                box(a+75,b+5,28,17,5,sea)
                txt("x"..it.qty,a+89,b+7,25,ink,true,"center")
            end
            txt(it.label,a+54,b+53,25,if focus then sea else paper,true,"center")
        end
    end
    local info=byId[selected]
    box(18,473,568,48,9,{24,42,55,1})
    box(18,484,3,26,1.5,sea)
    if info and info.full then
        txt(info.fullName,32,480,26,paper,true)
        txt(info.source,32,500,24,sea,true)
        if info.hash then
            if info.qty>1 then
                txt(tostring(info.qty).." / 32",w-32,480,26,sea,true,"right")
                txt(portionText(info).." each",w-32,500,24,paper,false,"right")
            else
                txt(portionText(info),w-32,490,26,paper,true,"right")
            end
        end
    else
        local title=if selected==1 then "Scuba gear" elseif selected==3 then "Save Position" else "Load Position"
        txt(title,32,490,26,sea,true)
    end
    local function button(i,left,label)
        local focus=selected==i
        box(left,531,280,34,8,if focus then sea else {36,48,65,1})
        txt(label,left+140,541,26,if focus then ink else paper,true,"center")
    end
    button(3,18,"Save Position")
    button(4,306,"Load Position")
    local focus=selected==1
    box(18,573,280,65,10,if focus then {22,59,66,1} else {28,38,54,1})
    if focus then box(18,586,3,39,1.5,sea) end
    scuba(x+26,y+579)
    txt("Scuba gear",91,590,26,paper,true)
    txt(if job then "CHECKING" elseif equipped then "EQUIPPED" else "AVAILABLE",91,610,23,if job then gold elseif equipped then sea else muted,true)
    local note=if warp then "Loading position... Esc cancels" elseif now<messageEnd then message
        elseif blocked then "Available in free roam"
        elseif selected==1 then "Wetsuit, mask and air tank."
        elseif info then (if info.hash then "Take out with a free hand." else "Take out with both hands free.")
        elseif selected==3 then (if mark then "Replace saved position: "..describeMark(mark) else "Save solo or with your nearby partner.")
        else describeMark(mark)..(if mark then string.format("   Z %.1f",mark.first.z) else "")
    box(20,651,6,6,3,sea)
    txt(note,35,647,24,muted,false)
    box(18,669,568,1,0,{65,80,98,1})
    local function key(a,width,label,action,primary)
        box(a,680,width,21,5,if primary then sea else {43,56,74,1})
        txt(label,a+width/2,684,24,if primary then ink else paper,true,"center")
        txt(action,a+width+9,684,24,paper,true)
    end
    key(18,68,"ARROWS","Select",false)
    local action=if info then "Take out" elseif selected==3 then "Save" elseif selected==4 then "Load" elseif equipped then "Unequip" else "Equip"
    key(if info then 184 else 245,54,"ENTER",action,true)
    if info then key(365,28,"Q","Drop",false) end
    key(499,40,"ESC","Close",false)
end
local function panel()
    local now=vise.time.clock()
    if not opened then
        if hasPrompt() then
            -- One action spacing above Throw, aligned to the native key column.
            local cx,cy=Draw.width()-54,Draw.height()-203
            local tx,ty=cx-25,cy-8
            local edge={0,0,0,0.96}
            for _,dx in {-1.35,1.35} do
                for _,dy in {-1.35,1.35} do
                    textAt("PUT IN POCKET",tx+dx,ty+dy,39,edge,true,"right")
                end
            end
            textAt("PUT IN POCKET",tx,ty,39,paper,true,"right")
            Draw.round_rect(cx-14,cy-14,28,28,5,paper)
            textAt("P",cx,cy-7,36,ink,true,"center")
        end
        if now<messageEnd then
            local mid=Draw.width()/2
            Draw.round_rect(mid-150,888,300,30,7,ink)
            textAt(message,mid,899,18,paper,true,"center")
        end
        return
    end
    if Canvas.ready and Draw.backend()=="overlay" then
        local original=Draw
        Canvas.building={w=604,h=712}
        Draw=Canvas
        local ok,err=pcall(layoutPanel,now)
        Draw=original
        Canvas.frame=if ok then Canvas.building else nil
        Canvas.building=nil
        if ok then return end
        Canvas.ready=false
        log("layout fallback: "..tostring(err))
    end
    -- Match the native overlay's viewport and scale if the kit takes over.
    local vw,vh=nil,nil
    if Draw.backend()=="overlay" and vise.ui.viewport_size then
        local valid,width,height=pcall(vise.ui.viewport_size)
        if valid and type(width)=="number" and type(height)=="number" and width>0 and height>0 then
            vw,vh=width,height
            Draw.set_screen(vw,1080*math.min(1.02*vh/1080,0.94*vw/604))
        end
    end
    local ok,err=pcall(layoutPanel,now)
    if vw and vh then Draw.set_screen(vw,vh) end
    if not ok and not Canvas.layoutError then
        Canvas.layoutError=true
        log("panel layout error: "..tostring(err))
    end
end
UI.hud(panel)
local controls={}
for _,name in {"INPUT_PHONE","INPUT_CELLPHONE_UP","INPUT_CELLPHONE_DOWN","INPUT_SCRIPT_PAD_UP","INPUT_SCRIPT_PAD_DOWN","INPUT_FRONTEND_UP","INPUT_FRONTEND_DOWN","INPUT_SCRIPT_PAD_LEFT","INPUT_SCRIPT_PAD_RIGHT","INPUT_FRONTEND_LEFT","INPUT_FRONTEND_RIGHT","INPUT_CELLPHONE_LEFT","INPUT_CELLPHONE_RIGHT","INPUT_FRONTEND_PAUSE","INPUT_FRONTEND_PAUSE_ALTERNATE","INPUT_FRONTEND_ACCEPT",
    "INPUT_FRONTEND_CANCEL","INPUT_JUMP","INPUT_SPRINT","INPUT_CONTEXT","INPUT_FRONTEND_SELECT"} do
    table.insert(controls,vise.joaat(name))
end
local function navigate(grid,current,col,dx,dy)
    local n=#grid
    local rows=math.ceil(n/5)
    local row=if current==1 then rows+1 else rows
    local index=0
    for i,entry in grid do
        if entry.id==current then
            index=i
            row=math.floor((i-1)/5)
            break
        end
    end
    if dx~=0 then
        if index>0 then
            local base=row*5
            local width=math.min(5,n-base)
            col=(index-base-1+dx)%width
        elseif row==rows then
            col=if current==3 then 3 else 1
        else
            return current,col
        end
    else
        row=(row+dy)%(rows+2)
    end
    -- Keep the preferred column across short rows and the lower controls.
    if row<rows then return grid[math.min(n,row*5+col+1)].id,col end
    if row==rows then return (if col<3 then 3 else 4),col end
    return 1,col
end
local preferredColumn=0
local nextCheck=0
-- Only the inventory panel uses the overlay. Keep world prompts on the native renderer.
local panelOverlay=false
local function overlayAvailable()
    return vise.ui and vise.ui.available and vise.ui.on_hud and vise.ui.draw_text and vise.ui.draw_rect and vise.ui.available() or false
end
local function panelRenderer(show)
    if show and not panelOverlay and overlayAvailable() then
        Draw.use("overlay")
        panelOverlay=true
    elseif not show and panelOverlay then
        -- The overlay replays its last frame until the draw list is emptied.
        Draw.begin_frame(0)
        Draw.use(nil)
        panelOverlay=false
    end
end
local function tick(dt)
    if not Canvas.fontChecked then
        Canvas.fontChecked=true
        local ok,id=pcall(vise.ui.load_font,"fonts/JX_Lato-Regular.ttf",19.2)
        if ok and type(id)=="number" and id>=0 then Canvas.font=id end
        log("panel font id="..tostring(Canvas.font))
    end
    local now=vise.time.clock()
    local toggle=vise.input.just_pressed("I")
    local close=opened and vise.input.just_pressed("ESC")
    if toggle or close then
        Canvas.frame=nil
        opened=not opened
        if opened then
            local grid=contents()
            selected=if #grid>0 then grid[1].id else 1
            preferredColumn=0
        end
        messageEnd=0
        releaseAt=now+0.20
        nextCheck=0
        log(if opened then "opened" else "closed")
    end
    if opened or now<releaseAt then
        if opened then
            pcall(N,"PAD::DISABLE_CONTROL_ACTION","i32,u32,b->",0,vise.joaat("INPUT_COVER"),false)
        end
        for _,id in controls do
            pcall(N,"PAD::DISABLE_CONTROL_ACTION","i32,u32,b->",0,id,false)
            pcall(N,"PAD::DISABLE_CONTROL_ACTION","i32,u32,b->",2,id,false)
        end
    end
    if warp then
        local ok,err=pcall(advanceWarp,now)
        if not ok then positionError(err) end
    end
    if opened and not toggle and not warp then
        local dy=if vise.input.just_pressed("DOWN") then 1 elseif vise.input.just_pressed("UP") then -1 else 0
        local dx=if vise.input.just_pressed("RIGHT") then 1 elseif vise.input.just_pressed("LEFT") then -1 else 0
        if dx~=0 or dy~=0 then
            if dy~=0 then dx=0 end
            selected,preferredColumn=navigate(contents(),selected,preferredColumn,dx,dy)
            messageEnd=0
        end
    end
    if job or now>=nextCheck then
        nextCheck=now+CHECK_S
        local who=player()
        blocked=not who or hands_off(who.ped)
        if job then watch_job(now) end
        if not who or blocked then
            resync,check_put_on=true,false
            equipped=false
        else
            if owner==who.name or wanted or job or check_put_on then
                watch_gear(who,now)
            else
                resync=false
                last_ped,last_char=who.ped,who.char
            end
            equipped=is_scuba(outfit(who.char,false))
        end
    end
    for _,item in items do
        local active=busyPickup()
        if not item.failed and (not active or active==item) then
            local ok,err=pcall(item.tick,now)
            if not ok then
                log(item.label.." error "..tostring(err))
                item.failed=true
                item.prompt=false
                item.wait,item.handoff,item.verifyAt=nil,nil,nil
            end
        else
            item.prompt=false
        end
    end
    local dropping=opened and not toggle and byId[selected]~=nil and vise.input.just_pressed("Q")
    if opened and not toggle and (dropping or vise.input.just_pressed("RETURN")) then
        if blocked then
            notice(T("busy"),false)
        elseif job or now<settle_until or check_put_on then
            notice("Changing clothes...",false)
        else
            if selected==1 then
                run(toggle_gear)
            elseif byId[selected]~=nil then
                local entry=byId[selected]
                local item=entry.owner or entry
                if not warp and not busyPickup() and item.full then
                    if entry.owner then item.slot=entry.slot end
                    local ok,err=pcall(run,if dropping then item.drop else item.take)
                    if not ok then log(item.label.." placement error "..tostring(err)) notice("Could not place item.",false) end
                end
            elseif not warp then
                local ok,err=pcall(run,if selected==3 then savePosition else loadPosition)
                if not ok then positionError(err) end
            end
        end
    end
    panelRenderer(opened)
    if opened or hasPrompt() or now<messageEnd+0.2 or now<releaseAt then UI.tick(dt) end
    if toggle and opened then log("inventory renderer="..tostring(Draw.backend())) end
end
local fault=false
vise.on_tick(function(dt)
    if fault or not vise.native.available() then return end
    local ok,err=pcall(tick,dt)
    if not ok then
        fault=true
        opened=false
        pcall(panelRenderer,false)
        pcall(endWarp)
    pcall(end_job)
        log("error: "..tostring(err))
    end
end)
vise.on_unload(function()
    opened=false
    for _,item in items do pcall(item.cleanup) end
    pcall(endWarp)
    pcall(end_job)
end)
if vise.ui and vise.ui.viewport_size then
    local valid,vw,vh=pcall(vise.ui.viewport_size)
    if valid then log("overlay viewport="..tostring(vw).."x"..tostring(vh)) end
end
log("inventory overlay available="..tostring(overlayAvailable()))
log("rounded overlay ready="..tostring(Canvas.ready))
-- Check the complete layout on load without opening the menu or drawing a frame.
if Canvas.ready then
    local original=Draw
    Canvas.building={w=604,h=712}
    Draw=Canvas
    local ok,err=pcall(layoutPanel,vise.time.clock())
    Draw=original
    log(if ok then "panel layout checked: "..#Canvas.building.." commands" else "panel check failed: "..tostring(err))
    Canvas.building=nil
end
log("0.89 ready | slots="..#contents().." | I / Arrows / Enter / Esc | scuba + positions + stereo + sandwiches + drinks (P)")

