-- Discworld Grouping — bundled flagship plugin.
--
-- See README.md for installation and
-- docs/superpowers/specs/2026-05-28-discworld-grouping-design.md for
-- the design.

local group_module = require("group")

local panel  = mud.panel("group")
local roster = group_module.make()

-- Opt out of the restart-on-settings-change default. Our only setting
-- (invite_sound) is read inline at the toast site, so the next invite
-- picks up the new value automatically — no restart needed, and skipping
-- it preserves the in-memory roster across edits.
settings.on("change", function() end)

-- ---------------------------------------------------------------------
-- Iframe bridge — push a fresh full-roster snapshot on every change
-- and on iframe `ready`. iframe → Lua `refresh` triggers `mud.send("gs")`.
-- ---------------------------------------------------------------------

local function push_roster()
  panel:post("roster", roster.snapshot())
end

panel:on_message("ready", function()
  push_roster()
end)

-- The panel has two refresh controls — one per Discworld command,
-- because the two commands' outputs are disjoint:
--   - `group status brief` carries the per-member roster lines we
--     actually parse (numeric self vitals, word-bucket other vitals,
--     ghost markers). The verbose `group status` form produces the
--     same per-member lines plus a `+++|name|+++` banner, but the
--     join event already populates group_name authoritatively, so
--     the banner is just spam from the refresh path. The banner
--     trigger stays registered for the case where a user types
--     `group status` directly into the input bar.
--   - `group shields` carries the per-member "Arcane protection for
--     X:-" blocks that discworld-magic's protection_report parses.
panel:on_message("refresh", function()
  mud.send("group status brief")
end)

panel:on_message("refresh_shields", function()
  mud.send("group shields")
end)

-- ---------------------------------------------------------------------
-- Group invitation toast.
--
-- The wire line carries both the inviter's full title and the literal
-- join target ("Use \"group join <target>\" to join."). We parse both
-- and post `invite` to the panel; the panel pins a toast at the bottom
-- with an Accept button that round-trips back here. The server gives
-- the user 120s to accept, so the panel auto-dismisses on that same
-- budget.
-- ---------------------------------------------------------------------
local INVITE_TIMEOUT_SECONDS = 120
local pending_invite_target = nil

local function clear_invite()
  if pending_invite_target ~= nil then
    pending_invite_target = nil
    panel:post("invite_clear", {})
  end
end

panel:on_message("accept_invite", function(d)
  local target = (type(d) == "table" and type(d.target) == "string" and d.target ~= "")
    and d.target or pending_invite_target
  if not target or target == "" then return end
  mud.send("group join " .. target)
  clear_invite()
end)

panel:on_message("dismiss_invite", function() clear_invite() end)

-- ---------------------------------------------------------------------
-- Authoritative self-name discovery from char.info.
--
-- We subscribe directly rather than reading discworld-vitals' var mirror
-- so this plugin works standalone and survives isolated reloads / load-
-- order races. char.info pushes are rare (login + occasional updates),
-- so the cost of an extra subscriber is effectively zero.
--
-- `self_capname` is cached so the on_you_joined trigger below can apply
-- it synchronously without re-reading the GMCP mirror on every group join.
-- ---------------------------------------------------------------------

local self_capname = nil

local function apply_self_capname(name)
  if type(name) ~= "string" or name == "" then return end
  self_capname = name
  roster.set_self_name(name)
  push_roster()
end

gmcp.on("char.info", function(_pkg, data)
  if type(data) == "table" then apply_self_capname(data.capname) end
end)

-- Startup hydration. gmcp.on doesn't replay frames pushed before
-- registration, so on plugin reload mid-session we'd be stuck on the
-- "You" placeholder until Discworld next bumped char.info — which may
-- be never. The GMCP mirror retains the last value across plugin reloads.
apply_self_capname(gmcp.get("char.info.capname"))

-- ---------------------------------------------------------------------
-- Cross-plugin events — shield state from discworld-magic.
--
-- discworld-magic owns all shield wire-parsing (self + other-player) and
-- emits the unified shield.up / shield.down events. We update the
-- per-row chip grid and push a fresh snapshot to the iframe.
-- ---------------------------------------------------------------------

events.on("net.mallard.discworld.shield.up", function(d)
  if type(d) ~= "table" then return end
  roster.on_shield_up(d.subject, d.type, d)
  push_roster()
end)

events.on("net.mallard.discworld.shield.down", function(d)
  if type(d) ~= "table" then return end
  roster.on_shield_down(d.subject, d.type)
  push_roster()
end)

-- `Arcane protection for X:` headers and "X has no arcane protection"
-- lines fire shield.cleared via discworld-magic's protection_report
-- module. Wipe every cell for that subject so the body lines that
-- follow the header (parsed by the same module) can repopulate from a
-- clean slate.
--
-- `target_kind` ("group" / "other") reflects the header form magic
-- saw: `:-` for group-member targets, bare `:` for non-player targets
-- like the user's horse via `mhas`. Roster row auto-add is gated on
-- "group" so a horse-cast doesn't inject the horse as a roster row.
-- If magic predates the field, `d.target_kind` is nil → defaults to
-- not auto-adding (same conservative behaviour as v0.3.x).
events.on("net.mallard.discworld.shield.cleared", function(d)
  if type(d) ~= "table" then return end
  roster.on_shield_cleared(d.subject, d.target_kind == "group")
  push_roster()
end)

-- ---------------------------------------------------------------------
-- Trigger registrations.
--
-- Patterns use Rust regex syntax (mud.trigger compiles via the regex
-- crate). Rust regex does NOT support lookaround, so Quow's `(?!\[|>)`
-- negative lookahead from QuowMinimap.xml is dropped — the anchored
-- `^[A-Za-z]+` leading character class already excludes lines that
-- start with `[` or `>`.
--
-- Captures are positional; see examples/plugins/discworld-sailing for
-- the precedent.
-- ---------------------------------------------------------------------

-- You joined: [groupname] You have joined the group.
--
-- char.info almost always lands at login — long before the user creates
-- or joins a group — so by the time on_you_joined fires, self_capname
-- is already cached from the gmcp subscription/hydration above. The live
-- char.info handler can't name the row itself (there's no self row at
-- login time), so we apply the cached name here when the row is born.
mud.trigger([==[^\[([^\]]+)\] You have joined the group\.$]==], function(m)
  roster.on_you_joined(m[1] or "")
  if self_capname then roster.set_self_name(self_capname) end
  clear_invite()
  push_roster()
end)

-- You left: [groupname] You have left the group.
mud.trigger([==[^\[([^\]]+)\] You have left the group\.$]==], function()
  roster.on_you_left()
  clear_invite()
  push_roster()
end)

-- Other joined: [groupname] Player has joined the group.
mud.trigger([==[^\[([^\]]+)\] ([A-Za-z]+) has joined the group\.$]==], function(m)
  roster.on_other_joined(m[2] or "")
  push_roster()
end)

-- Other left: [groupname] Player has left the group.
mud.trigger([==[^\[([^\]]+)\] ([A-Za-z]+) has left the group\.$]==], function(m)
  roster.on_other_left(m[2] or "")
  push_roster()
end)

-- Leadership changed (third-person): [groupname] Player is now the leader
-- of the group. Apply immediately so the badge moves without waiting for
-- a status refresh. "is" (vs. the self form's "are") keeps this from
-- matching the first-person line below.
mud.trigger([==[^\[([^\]]+)\] ([A-Za-z]+) is now the leader of the group\.$]==], function(m)
  roster.on_leader_changed(m[2] or "")
  push_roster()
end)

-- Leadership changed (first-person): [groupname] You are now the leader of
-- the group. Names no player, so route it to the self row.
mud.trigger([==[^\[([^\]]+)\] You are now the leader of the group\.$]==], function()
  roster.on_self_leader()
  push_roster()
end)

-- Leadership changed (appointment): [groupname] By the power vested in
-- <appointer>, <newleader> has been appointed as the new leader of the
-- group. Unlike the "is now the leader" line, this form names the new
-- leader in the third person even when it's you — so route the captured
-- name (m[3]) through on_leader_changed, which maps it onto the self row
-- when the name matches.
mud.trigger(
  [==[^\[([^\]]+)\] By the power vested in [A-Za-z]+, ([A-Za-z]+) has been appointed as the new leader of the group\.$]==],
  function(m)
    roster.on_leader_changed(m[2] or "")
    push_roster()
  end)

-- Leader detection. `group status brief` marks the leader only on an
-- OTHER member's line (a trailing `(L)`); when YOU are the leader it omits
-- the marker entirely and your self line is indistinguishable from a
-- non-leader's. So the OTHER status triggers test their captured tail via
-- group.tail_marks_leader, while the self line (always first in a dump)
-- tentatively claims leadership inside on_status_self — any following
-- (L)-tagged other-line overrides it. See group.lua for the full rationale.
local tail_marks_leader = group_module.tail_marks_leader

-- Self gs line: Player; Hp: x/y Gp: x/y.
-- No `$` anchor — the line can carry trailing idle markers we ignore.
-- Use m:raw to keep the player name a string regardless of how the
-- regex evolves: m[1] would auto-coerce a future all-digits capture
-- to a number, which would break downstream table-key uses.
-- The numeric captures auto-coerce through the field accessor.
mud.trigger(
  [==[^([A-Za-z]+); Hp: (\d+)/(\d+) Gp: (\d+)/(\d+)\.]==],
  function(m)
    roster.on_status_self(
      m:raw(1) or "",
      m[2] or 0, m[3] or 1,
      m[4] or 0, m[5] or 1
    )
    push_roster()
  end)

-- Other gs line: Player is <hp-word> and <gp-word>.[ markers]
-- The `(.*)` tail capture covers `gsb`'s ` (Idle: X:YY) (L)` and the
-- verbose `group status` `   Idle: X:YY.  He is the current leader of the
-- group.` forms; tail_marks_leader handles both.
mud.trigger(
  [==[^ *([A-Za-z]+) is (unhurt|almost unhurt|scratched|slightly hurt|slightly injured|injured|slightly wounded|wounded|badly wounded|heavily wounded|seriously wounded|critically wounded|near death) and (refreshed|clear of mind|concentrated|slightly confused|confused|slightly fatigued|fatigued|very fatigued|highly fatigued|severely fatigued|near unconscious)\.(.*)]==],
  function(m)
    roster.on_status_other(m[1] or "", m[2] or "", m[3] or "", tail_marks_leader(m:raw(4)))
    push_roster()
  end)

-- Other gs line (ghost): Player is perfectly healthy, for a ghost.
mud.trigger(
  [==[^ *([A-Za-z]+) is perfectly healthy, for a ghost\.(.*)]==],
  function(m)
    roster.on_status_ghost(m[1] or "", tail_marks_leader(m:raw(2)))
    push_roster()
  end)

-- Group invitation. Wire form (single line at cols=999):
--   You have been invited by <Title Name> to join his/her group called
--   '<group-name>'.  You have 120 seconds to join the group before the
--   invitation is withdrawn.  Use "group join <target>" to join.
--
-- We need both halves: the title (display) and the target (the literal
-- word the server matches after "group join"). The title can include
-- prefixes/suffixes (e.g. "Terrible Kiki totally") so we don't try to
-- derive the join target from it — we read it back out of the
-- server-suggested command at the tail of the line.
--
-- Optional chime gated by the `invite_sound` setting; the toast always
-- shows. `.+?` is non-greedy so the leading capture stops at the first
-- " to join" rather than swallowing past the group-called clause.
mud.trigger(
  [==[^You have been invited by (.+?) to join .+? group called '.+?'\..+Use "group join (\w+)" to join\.]==],
  function(m)
    local inviter = m:raw(1) or ""
    local raw_target = m:raw(2)
    local target = (raw_target and raw_target:lower()) or ""
    if target == "" then return end
    pending_invite_target = target
    panel:post("invite", {
      inviter    = inviter,
      target     = target,
      timeout_ms = INVITE_TIMEOUT_SECONDS * 1000,
    })
    if settings.get("invite_sound") then
      mud.play_sound("mallard:chime-high")
    end
  end)

-- Make the suggested `group join <name>` command at the tail of the
-- invitation line clickable, so accepting from the game output (instead
-- of the panel toast) is also a single click. The clicked span sends
-- the same command verbatim.
mud.replace(
  [[^(.+Use ")(group join \w+)(" to join\.)$]],
  function(m)
    return mud.span(m[1])
      .. mud.span(m[2], { send = m[2] })
      .. mud.span(m[3])
  end
)

-- Verbose `group status` banner: leading spaces, run of `+`, then
-- `|<group-name>|`, then more `+`. Mallard advertises cols=999 over
-- NAWS so this banner arrives as a single un-wrapped line.
-- Only sets group_name when we don't already have one from a join
-- event (avoids overriding the authoritative source).
mud.trigger([==[^ *\++\|([^|]+)\|\++]==], function(m)
  roster.on_banner_group_name(m[1] or "")
  push_roster()
end)
