-- Roster state machine for discworld-grouping.
--
-- Pure Lua; no host-API dependencies. Tests require this module directly
-- under busted (see spec/group_spec.lua).
--
-- Usage:
--   local group = require("group")
--   local roster = group.make()
--   roster.on_you_joined(group_name)
--   roster.on_other_joined(player)
--   roster.on_status_self(player, hp, hpmax, gp, gpmax)
--   ...
--   local snap = roster.snapshot()             -- Lua table
--   local snap_json = roster.snapshot_json()   -- JSON string for iframe push

local status_maps = require("status_maps")
local shield_store = require("shield_store")

local M = {}

local function now_seconds()
  return os.time()
end

-- True when a roster status-line tail names the group leader. Discworld
-- marks the leader two ways depending on the command that produced the
-- line: `group status brief` (what the refresh button sends) appends a
-- literal `(L)` after the trailing period (`... Gp: x/y. (Idle: 0:03)
-- (L)`), while verbose `group status` spells it out (`... He is the
-- current leader of the group.`). Callers pass the captured tail past the
-- first period; we test for either marker so leadership tracks regardless
-- of which form arrived. Pure string logic — exported so main.lua's
-- triggers and the spec suite share one implementation.
function M.tail_marks_leader(tail)
  if type(tail) ~= "string" then return false end
  return tail:find("(L)", 1, true) ~= nil
      or tail:find("current leader of the group", 1, true) ~= nil
end

-- Find a member row by name (case-insensitive). Discworld names are
-- unique regardless of the capitalisation a player picks for their
-- capname ("aVocado", "AVOCADO"), and the same character can appear in
-- different cases across wire sources (char.info.capname vs. a status
-- line vs. an `Arcane protection for X:-` header). Keying identity
-- case-insensitively keeps one row per character no matter which
-- spelling arrived first. Returns index or nil.
local function find_index(members, name)
  if type(name) ~= "string" then return nil end
  local lname = name:lower()
  for i, m in ipairs(members) do
    if type(m.name) == "string" and m.name:lower() == lname then return i end
  end
  return nil
end

-- Quow's FilterPlayerName, adapted. Look for a case-insensitive match of
-- the whole raw name against an existing roster row, then a per-word
-- match. Returns the *existing row's stored name* (preserving whatever
-- capname/display spelling that row already holds) rather than a
-- re-cased copy of the input, so downstream writes land on the one
-- canonical row. Returns nil when no row matches.
local function filter_player_name(members, raw)
  if type(raw) ~= "string" or raw == "" then return nil end
  local idx = find_index(members, raw)
  if idx then return members[idx].name end
  for word in raw:gmatch("%w+") do
    local widx = find_index(members, word)
    if widx then return members[widx].name end
  end
  return nil
end

function M.make()
  local roster = {
    group_name      = nil,
    last_refresh_at = nil,
    members         = {},
  }

  local sstore = shield_store.make()

  local function self_row()
    return roster.members[1]
  end

  -- Idempotent member-add. Skips if `player` already matches a roster
  -- row by exact name. Used by `on_other_joined` (a join event) and
  -- by `on_shield_cleared` when the wire form tells us the subject is
  -- a group member, so a shields-first refresh still surfaces every
  -- group member.
  local function ensure_member(player)
    if type(player) ~= "string" or player == "" then return end
    if find_index(roster.members, player) then return end
    roster.members[#roster.members + 1] = {
      name      = player,
      hp        = nil,
      gp        = nil,
      ghost     = false,
      leader    = false,
      is_self   = false,
      joined_at = now_seconds(),
    }
  end

  function roster.on_you_joined(group_name)
    roster.group_name      = group_name
    roster.last_refresh_at = nil   -- prior group's age chip is stale; reset
    roster.members = {
      {
        name      = "You",
        hp        = nil,
        gp        = nil,
        ghost     = false,
        leader    = false,
        is_self   = true,
        joined_at = now_seconds(),
      },
    }
  end

  function roster.on_you_left()
    roster.group_name      = nil
    roster.last_refresh_at = nil
    roster.members         = {}
    sstore.clear()
  end

  -- Set the group name without resetting the roster. Used when we
  -- discover the name from the verbose `group status` banner during a
  -- mid-session reconnect (we never saw the join event). Skips if a
  -- name is already known — the join event is authoritative.
  function roster.on_banner_group_name(name)
    if roster.group_name == nil and type(name) == "string" and name ~= "" then
      roster.group_name = name
    end
  end

  -- Wire-side names from the join/leave triggers can arrive with
  -- non-title-case (Discworld allows e.g. `aVocado` / `sYa`). Roster
  -- rows added via on_status_other are stored title-cased through
  -- filter_player_name, so a raw lookup on `aVocado` would miss the
  -- `Avocado` row. Normalize at both add and remove paths so the
  -- handlers stay aligned regardless of wire casing.
  local function normalize(raw)
    if type(raw) ~= "string" or raw == "" then return raw end
    local matched = filter_player_name(roster.members, raw)
    if matched then return matched end
    -- No existing row matches; title-case so the row we *create* lines
    -- up with what on_status_other would produce for the same wire name.
    local titled = raw:gsub("(%a)(%w*)", function(a, b) return a:upper() .. b:lower() end)
    return titled
  end

  -- Self shields are stored under a stable sentinel key — never under
  -- the live row name. The self row's name changes ("You" → "Bigwig"
  -- the first time on_status_self runs), and if we keyed self entries
  -- by the live name the rename would orphan them on the next refresh.
  -- snapshot() below looks up the self row's shields by this sentinel
  -- and other members' by their wire name.
  local SELF_KEY = "self"

  -- Fold any non-self row whose name matches `canonical` into the self
  -- row: transfer that row's shield state to SELF_KEY, then drop the
  -- row. Called after a self-row rename in on_status_self.
  --
  -- This handles the order: `Arcane protection for Quack:-` lands
  -- before we know the user is Quack (no char.info yet, or it hasn't
  -- arrived in time), so on_shield_cleared falls through to
  -- ensure_member and adds a stranger "Quack" row with shields under
  -- the "Quack" key. Once gsb arrives and the self row gets renamed
  -- to "Quack", that stranger row is unambiguously the user — fold
  -- it in instead of leaving a duplicate.
  local function absorb_duplicate_into_self(canonical)
    if type(canonical) ~= "string" or canonical == "" then return end
    local lcanon = canonical:lower()
    for i = #roster.members, 2, -1 do
      if type(roster.members[i].name) == "string"
         and roster.members[i].name:lower() == lcanon then
        -- Shields were stored under the duplicate row's own name, which
        -- may differ in case from `canonical` — key off the row name.
        local dup_name = roster.members[i].name
        local prev = sstore.snapshot_for(dup_name)
        if prev then
          for _, t in ipairs(shield_store.TYPES) do
            local cell = prev[t]
            if cell and cell.up then sstore.on_up(SELF_KEY, t, cell) end
          end
          sstore.on_player_left(dup_name)
        end
        table.remove(roster.members, i)
      end
    end
  end

  function roster.on_other_joined(player)
    ensure_member(normalize(player))
  end

  function roster.on_other_left(player)
    local name = normalize(player)
    local idx = find_index(roster.members, name)
    if idx then table.remove(roster.members, idx) end
    sstore.on_player_left(name)
  end

  -- Leadership is exclusive — at most one row carries leader = true.
  local function clear_all_leaders()
    for _, m in ipairs(roster.members) do m.leader = false end
  end

  function roster.on_status_self(player, hp, hpmax, gp, gpmax)
    local row = self_row()
    if not row then
      -- gs landed before a you-joined trigger fired; create the self
      -- row defensively. Group name unknown; leave as nil.
      row = {
        name      = player or "You",
        hp        = nil,
        gp        = nil,
        ghost     = false,
        leader    = false,
        is_self   = true,
        joined_at = now_seconds(),
      }
      roster.members = { row }
    end
    -- Canonicalise the wire name so the self row matches the same
    -- form shield events and other-row writes use. Then collapse any
    -- non-self row with that same canonical name (created by
    -- on_shield_cleared before we knew the user's identity).
    local canonical = (player and player ~= "") and normalize(player) or row.name
    row.name  = canonical
    row.ghost = false
    if type(hp) == "number" and type(hpmax) == "number" and hpmax > 0 then
      row.hp = math.floor(hp / hpmax * 100 + 0.5)
    end
    if type(gp) == "number" and type(gpmax) == "number" and gpmax > 0 then
      row.gp = math.floor(gp / gpmax * 100 + 0.5)
    end
    absorb_duplicate_into_self(canonical)
    -- The self numeric line is always the FIRST line of a `group status
    -- brief` dump, and gsb never marks the self row: even when you ARE
    -- the leader it omits the (L) marker entirely and tags whichever
    -- OTHER member leads. So treat this line as the dump's start and
    -- tentatively claim leadership for self, clearing everyone else. Any
    -- following other-line carrying (L) overrides this (see
    -- on_status_other); if none does, self is correctly left as leader.
    clear_all_leaders()
    row.leader = true
    roster.last_refresh_at = now_seconds()
  end

  function roster.on_status_other(raw_player, hp_word, gp_word, is_leader)
    -- normalize falls through to a title-cased form when no row
    -- matches, so the row we *create* below stores the canonical name.
    -- Discworld emits inconsistent casing across commands ("AVocado" in
    -- `group status`, "aVocado" in the leave event); canonicalising on
    -- write keeps the roster aligned regardless of which command we
    -- saw first.
    local player = normalize(raw_player)
    local idx    = find_index(roster.members, player)
    local row
    if idx then
      row = roster.members[idx]
    else
      -- Placeholder-promotion: verbose `group status` uses the same
      -- "<name> is <hp> and <gp>." shape for self as for others, so
      -- self lines reach this handler. If the self row is still on
      -- the placeholder name "You" (no `gs` / no GMCP char.info has
      -- landed yet) AND we've never seen this name before, assume it
      -- IS self and rename the placeholder rather than creating a
      -- stranger row. In practice the GMCP char.info subscription in
      -- main.lua almost always renames the self row before this code
      -- path can fire — this is the cold-start safety net.
      local self_r = roster.members[1]
      if self_r and self_r.is_self and self_r.name == "You" then
        self_r.name = player
        row = self_r
      else
        row = {
          name      = player,
          hp        = nil,
          gp        = nil,
          ghost     = false,
          leader    = false,
          is_self   = false,
          joined_at = now_seconds(),
        }
        roster.members[#roster.members + 1] = row
      end
    end
    row.hp    = status_maps.hp[hp_word] or row.hp
    row.gp    = status_maps.gp[gp_word] or row.gp
    row.ghost = false
    -- A (L) marker on an other-line is authoritative for the whole group:
    -- it overrides the tentative self claim from on_status_self. A line
    -- without the marker only clears its own row, so self's tentative
    -- claim survives a dump in which no other member is tagged.
    if is_leader then
      clear_all_leaders()
      row.leader = true
    else
      row.leader = false
    end
    roster.last_refresh_at = now_seconds()
  end

  -- Authoritative rename — driven by the GMCP `char.info` frame at
  -- login (see main.lua). Idempotent; safe to call on every char.info
  -- delivery. Refuses to rename onto a name that already belongs to
  -- another roster row (Discworld names are unique, but defensive).
  function roster.set_self_name(name)
    if type(name) ~= "string" or name == "" then return end
    local self_r = roster.members[1]
    if not self_r or not self_r.is_self then return end
    if self_r.name == name then return end
    local collision = find_index(roster.members, name)
    if collision and collision ~= 1 then return end
    self_r.name = name
  end

  function roster.on_status_ghost(raw_player, is_leader)
    local player = normalize(raw_player)
    local idx    = find_index(roster.members, player)
    local row
    if idx then
      row = roster.members[idx]
    else
      row = {
        name      = player,
        hp        = nil,
        gp        = nil,
        ghost     = false,
        leader    = false,
        is_self   = false,
        joined_at = now_seconds(),
      }
      roster.members[#roster.members + 1] = row
    end
    row.hp    = 0
    row.gp    = 0
    row.ghost = true
    if is_leader then
      clear_all_leaders()
      row.leader = true
    else
      row.leader = false
    end
    roster.last_refresh_at = now_seconds()
  end

  -- Discworld posts a one-off line to the group when leadership changes
  -- (`[group] Dilbo is now the leader of the group.`). Apply it
  -- immediately rather than waiting for the next status refresh: mark the
  -- named member leader and clear everyone else. The new leader is by
  -- definition a current member, so ensure a row the way a join event
  -- would if we somehow haven't seen them yet.
  function roster.on_leader_changed(player)
    local name = normalize(player)
    if type(name) ~= "string" or name == "" then return end
    ensure_member(name)
    clear_all_leaders()
    local idx = find_index(roster.members, name)
    if idx then roster.members[idx].leader = true end
  end

  -- The promoted player sees the first-person form instead
  -- (`[group] You are now the leader of the group.`), which names no
  -- player — so route it straight to the self row.
  function roster.on_self_leader()
    local self_r = roster.members[1]
    if not self_r or not self_r.is_self then return end
    clear_all_leaders()
    self_r.leader = true
  end

  -- protection_report.lua emits shield events with subject = the
  -- wire-captured player name (it can't tell "self" from any other
  -- name). Canonicalise the subject so the shield-store key matches
  -- the roster row name regardless of how the wire spelled it
  -- ("Arcane protection for sYa:-" vs "SYa is unhurt and refreshed."
  -- — both should land on the same "Sya" row). Then compare against
  -- members[1].name so the chip routes to SELF_KEY when on_status_self
  -- has already renamed the self row.
  local function resolve_subject(subject)
    if subject == "self" then return SELF_KEY end
    if type(subject) ~= "string" or subject == "" then return subject end
    local canonical = normalize(subject)
    local me = roster.members[1]
    if me and me.is_self and canonical == me.name then
      return SELF_KEY
    end
    return canonical
  end

  function roster.on_shield_up(subject, type_, details)
    local name = resolve_subject(subject)
    if type(name) ~= "string" or name == "" then return end
    sstore.on_up(name, type_, details)
  end

  function roster.on_shield_down(subject, type_)
    local name = resolve_subject(subject)
    if type(name) ~= "string" or name == "" then return end
    sstore.on_down(name, type_)
  end

  -- shield.cleared — magic plugin saw an `Arcane protection for X:`
  -- header (or "X has no arcane or divine protection"). Reset every
  -- cell for that subject; the body lines that follow the header
  -- repopulate via on_shield_up.
  --
  -- `is_group_member` reflects the header form discworld-magic saw
  -- (target_kind == "group" — trailing `:-` — vs "other" — trailing
  -- bare `:`, e.g. the user's horse via `mhas`). Only ensure a roster
  -- row in the group-member case, so a shields-first refresh still
  -- populates the chip grid against the correct member list, but a
  -- horse-cast doesn't inject the horse as a group member.
  function roster.on_shield_cleared(subject, is_group_member)
    local name = resolve_subject(subject)
    if type(name) ~= "string" or name == "" then return end
    if is_group_member and name ~= SELF_KEY then ensure_member(name) end
    sstore.on_cleared(name)
  end

  function roster.ensure_member(player) ensure_member(player) end

  function roster.snapshot()
    -- Returns a shallow copy of the roster (members are copied so callers
    -- can't mutate internal state by accident).
    local members = {}
    for i, m in ipairs(roster.members) do
      members[i] = {
        name      = m.name,
        hp        = m.hp,
        gp        = m.gp,
        ghost     = m.ghost,
        leader    = m.leader or false,
        is_self   = m.is_self,
        joined_at = m.joined_at,
        shields   = (m.is_self and sstore.snapshot_for(SELF_KEY))
                    or sstore.snapshot_for(m.name)
                    or shield_store.default_row(),
      }
    end
    return {
      group_name      = roster.group_name,
      last_refresh_at = roster.last_refresh_at,
      members         = members,
    }
  end

  function roster.snapshot_json()
    -- mlua's vanilla state doesn't ship a JSON encoder; the plugin
    -- runtime injects `json.encode` via the host. For unit-test
    -- convenience this helper falls back to a hand-rolled encoder when
    -- `json` isn't present in the global table.
    local snap = roster.snapshot()
    if rawget(_G, "json") and _G.json.encode then
      return _G.json.encode(snap)
    end
    return M._encode(snap)
  end

  return roster
end

-- Minimal JSON encoder used by snapshot_json when `json` isn't injected
-- (i.e. under the vanilla mlua test harness). Handles only the shapes
-- the roster snapshot can produce: nil, bool, number, string, array,
-- string-keyed map.
local function encode_value(v)
  if v == nil then return "null" end
  local t = type(v)
  if t == "boolean" then return tostring(v) end
  if t == "number"  then return tostring(v) end
  if t == "string"  then
    return '"' .. v:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n') .. '"'
  end
  if t == "table"   then
    -- Array iff keys are 1..#v with no gaps.
    local n = #v
    local is_array = true
    local count = 0
    for k in pairs(v) do
      count = count + 1
      if type(k) ~= "number" then is_array = false; break end
    end
    if is_array and count == n then
      local parts = {}
      for i = 1, n do parts[i] = encode_value(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local parts = {}
    for k, vv in pairs(v) do
      parts[#parts + 1] = '"' .. tostring(k) .. '":' .. encode_value(vv)
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  error("unsupported type for snapshot_json: " .. t)
end

function M._encode(value) return encode_value(value) end

return M
