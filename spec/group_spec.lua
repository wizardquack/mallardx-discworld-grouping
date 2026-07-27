local group = require("group")

-- Find a snapshot member row by name. Returns the row table or nil.
local function member(snap, name)
  for _, m in ipairs(snap.members) do
    if m.name == name then return m end
  end
  return nil
end

describe("group.tail_marks_leader", function()
  it("is false for non-strings", function()
    assert.is_false(group.tail_marks_leader(nil))
    assert.is_false(group.tail_marks_leader(42))
    assert.is_false(group.tail_marks_leader({}))
  end)

  it("is false for an empty / leader-free tail", function()
    assert.is_false(group.tail_marks_leader(""))
    assert.is_false(group.tail_marks_leader(" (Idle: 0:03)"))
    assert.is_false(group.tail_marks_leader("   Idle: 1:20."))
  end)

  it("detects the brief `(L)` marker", function()
    assert.is_true(group.tail_marks_leader(" (L)"))
    assert.is_true(group.tail_marks_leader(" (Idle: 0:03) (L)"))
  end)

  it("detects the verbose `current leader of the group` marker", function()
    assert.is_true(group.tail_marks_leader(
      "   Idle: 1:20.  He is the current leader of the group."))
    assert.is_true(group.tail_marks_leader(
      "  She is the current leader of the group."))
  end)
end)

describe("group roster — membership", function()
  it("starts empty (no group, no members)", function()
    local snap = group.make().snapshot()
    assert.is_nil(snap.group_name)
    assert.equals(0, #snap.members)
  end)

  it("on_you_joined creates a single self row", function()
    local r = group.make()
    r.on_you_joined("turtles")
    local snap = r.snapshot()
    assert.equals("turtles", snap.group_name)
    assert.equals(1, #snap.members)
    assert.is_true(snap.members[1].is_self)
    assert.equals("You", snap.members[1].name)
    assert.is_false(snap.members[1].leader)
  end)

  it("set_self_name renames the self row", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.set_self_name("Bigwig")
    assert.equals("Bigwig", r.snapshot().members[1].name)
  end)

  it("on_other_joined adds, on_other_left removes (case-normalising)", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("aVocado")            -- non-title wire casing
    assert.is_not_nil(member(r.snapshot(), "Avocado"))
    r.on_other_left("AVOCADO")
    assert.is_nil(member(r.snapshot(), "Avocado"))
  end)

  it("on_you_left clears the roster", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_you_left()
    local snap = r.snapshot()
    assert.is_nil(snap.group_name)
    assert.equals(0, #snap.members)
  end)
end)

describe("group roster — vitals", function()
  it("on_status_self converts hp/gp to percentages", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_status_self("Bigwig", 30, 120, 5, 20)
    local self_row = r.snapshot().members[1]
    assert.equals(25, self_row.hp)   -- 30/120
    assert.equals(25, self_row.gp)   -- 5/20
  end)

  it("on_status_other maps word buckets via status_maps", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_other("Avocado", "badly wounded", "fatigued", false)
    local row = member(r.snapshot(), "Avocado")
    assert.equals(30, row.hp)
    assert.equals(40, row.gp)
    assert.is_false(row.ghost)
  end)

  it("on_status_ghost flags the row and zeroes vitals", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_ghost("Avocado", false)
    local row = member(r.snapshot(), "Avocado")
    assert.is_true(row.ghost)
    assert.equals(0, row.hp)
    assert.equals(0, row.gp)
  end)
end)

describe("group roster — leader tracking", function()
  it("every snapshot row carries a boolean leader field", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    for _, m in ipairs(r.snapshot().members) do
      assert.equals("boolean", type(m.leader))
      assert.is_false(m.leader)
    end
  end)

  -- gsb marks the leader ONLY on an other-member's line; when you are the
  -- leader, no line carries (L) and the self line is unmarked. The self
  -- numeric line is always first in a dump, so on_status_self tentatively
  -- claims leadership for self and any later (L) overrides it.
  it("self is the leader when a gsb dump marks no other member (L)", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_other_joined("Brodfist")
    -- A full gsb pass with self first and no (L) anywhere → self leads.
    r.on_status_self("Bigwig", 100, 100, 100, 100)
    r.on_status_other("Avocado", "unhurt", "refreshed", false)
    r.on_status_other("Brodfist", "unhurt", "refreshed", false)
    assert.is_true(r.snapshot().members[1].leader)
    assert.is_false(member(r.snapshot(), "Avocado").leader)
    assert.is_false(member(r.snapshot(), "Brodfist").leader)
  end)

  it("an (L) on another member's line overrides the self claim", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_self("Bigwig", 100, 100, 100, 100)         -- self claims
    r.on_status_other("Avocado", "unhurt", "refreshed", true)  -- (L) overrides
    assert.is_false(member(r.snapshot(), "Bigwig").leader)
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)

  it("a status dump resolves to exactly one leader", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_other_joined("Brodfist")
    -- One full `gsb` pass: self first + two others, Brodfist marked leader.
    r.on_status_self("Bigwig", 100, 100, 100, 100)
    r.on_status_other("Avocado", "unhurt", "refreshed", false)
    r.on_status_other("Brodfist", "unhurt", "refreshed", true)
    local leaders = 0
    for _, m in ipairs(r.snapshot().members) do
      if m.leader then leaders = leaders + 1 end
    end
    assert.equals(1, leaders)
    assert.is_true(member(r.snapshot(), "Brodfist").leader)
  end)

  it("clears the prior leader on handoff across refreshes", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    -- Refresh 1: nobody else tagged → self is leader.
    r.on_status_self("Bigwig", 100, 100, 100, 100)
    r.on_status_other("Avocado", "unhurt", "refreshed", false)
    assert.is_true(member(r.snapshot(), "Bigwig").leader)
    -- Refresh 2: leadership handed to Avocado (its line now carries (L)).
    r.on_status_self("Bigwig", 100, 100, 100, 100)
    r.on_status_other("Avocado", "unhurt", "refreshed", true)
    assert.is_false(member(r.snapshot(), "Bigwig").leader)
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)

  it("a ghosted leader keeps the flag when still marked", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_ghost("Avocado", true)
    local row = member(r.snapshot(), "Avocado")
    assert.is_true(row.ghost)
    assert.is_true(row.leader)
  end)

  it("on_leader_changed marks the named member and clears others", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_self("Bigwig", 100, 100, 100, 100)   -- self tentatively leads
    r.on_leader_changed("Avocado")
    assert.is_false(member(r.snapshot(), "Bigwig").leader)
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)

  it("on_leader_changed normalises wire casing", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_leader_changed("aVocado")
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)

  it("on_leader_changed ensures a row for an unseen leader", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_leader_changed("Dilbo")
    local row = member(r.snapshot(), "Dilbo")
    assert.is_not_nil(row)
    assert.is_true(row.leader)
  end)

  it("on_leader_changed maps onto the self row when you are named", function()
    -- The "appointed as the new leader" line names the new leader in the
    -- third person even when it's you; on_leader_changed must resolve the
    -- self row by name rather than adding a duplicate.
    local r = group.make()
    r.on_you_joined("turtles")
    r.set_self_name("Quack")
    r.on_other_joined("Dilbo")
    r.on_status_other("Dilbo", "unhurt", "refreshed", true)  -- Dilbo leads
    r.on_leader_changed("Quack")                             -- appointed self
    assert.equals(2, #r.snapshot().members)                  -- no duplicate row
    assert.is_true(member(r.snapshot(), "Quack").leader)
    assert.is_true(r.snapshot().members[1].leader)           -- it's the self row
    assert.is_false(member(r.snapshot(), "Dilbo").leader)
  end)

  it("on_self_leader marks the self row and clears others", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_other("Avocado", "unhurt", "refreshed", true)  -- other leads
    r.set_self_name("Bigwig")
    r.on_self_leader()
    assert.is_true(member(r.snapshot(), "Bigwig").leader)
    assert.is_false(member(r.snapshot(), "Avocado").leader)
  end)

  it("end-to-end via the wire-tail markers parsed by tail_marks_leader", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    -- Simulate the main.lua trigger path: self line first (claims), then
    -- an other-line whose captured tail carries (L).
    r.on_status_self("Bigwig", 100, 100, 100, 100)
    r.on_status_other("Avocado", "unhurt", "refreshed",
      group.tail_marks_leader(" (Idle: 0:01) (L)"))     -- leader
    assert.is_false(member(r.snapshot(), "Bigwig").leader)
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)
end)

describe("group roster — self identity is case-insensitive", function()
  -- Discworld lets players pick any capitalisation for their own name
  -- ("aVocado", "AVOCADO", "McSporran"). char.info.capname carries that
  -- exact form and set_self_name stores it verbatim, but every wire path
  -- that names a player (status lines, `Arcane protection for X:-`
  -- headers) title-cases through normalize(). When the capname isn't
  -- title-case, the self row name and the normalized wire name diverge,
  -- so a shields report for self spawns a duplicate stranger row and the
  -- self chips never light up. Roster identity must be case-insensitive.

  it("does not duplicate self when the capname is non-title-case", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.set_self_name("aVocado")               -- capname from char.info
    -- `group shields` block for self: header fires shield.cleared with the
    -- capname spelling, tagged as a group member.
    r.on_shield_cleared("aVocado", true)
    local snap = r.snapshot()
    assert.equals(1, #snap.members)          -- no stranger duplicate
    assert.is_true(snap.members[1].is_self)
    assert.equals("aVocado", snap.members[1].name)
  end)

  it("routes self shields to the self row for a non-title-case capname", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.set_self_name("AVOCADO")
    r.on_shield_cleared("AVOCADO", true)
    r.on_shield_up("AVOCADO", "eff", { item = "Steelwing" })
    local snap = r.snapshot()
    assert.equals(1, #snap.members)
    assert.is_true(snap.members[1].shields.eff.up)
    assert.equals("Steelwing", snap.members[1].shields.eff.item)
  end)

  it("collapses a status line whose caps differ from the capname", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.set_self_name("McSporran")
    -- Verbose `group status` renders the self line; if the server echoes a
    -- different case it must still map onto the one self row.
    r.on_status_other("MCSPORRAN", "unhurt", "refreshed", false)
    local snap = r.snapshot()
    assert.equals(1, #snap.members)
    assert.is_true(snap.members[1].is_self)
  end)

  -- The cold-start ordering that predates the self row's identity: a
  -- `group shields` refresh lands before char.info, so on_shield_cleared
  -- falls through to ensure_member and spawns a stranger row (title-cased
  -- via normalize) with shields under that stranger key. Once identity
  -- arrives, on_status_self must fold that stranger back into the self
  -- row AND carry its shields over to SELF_KEY. This exercises
  -- absorb_duplicate_into_self, which keys the transfer off the stranger
  -- row's own spelling — the branch the set_self_name-first tests above
  -- never reach.

  it("folds a shields-first stranger row into self for a non-title-case capname", function()
    local r = group.make()
    r.on_you_joined("turtles")
    -- No char.info yet: the self row is still the "You" placeholder when
    -- the shields refresh arrives and spawns a stranger.
    r.on_shield_cleared("aVocado", true)
    r.on_shield_up("aVocado", "eff", { item = "Steelwing" })
    assert.equals(2, #r.snapshot().members)          -- You + stranger, pre-identity

    -- Identity lands: char.info (set_self_name) then the gsb self line.
    r.set_self_name("aVocado")
    r.on_status_self("aVocado", 100, 100, 100, 100)

    local snap = r.snapshot()
    assert.equals(1, #snap.members)                  -- stranger absorbed
    assert.is_true(snap.members[1].is_self)
    assert.is_true(snap.members[1].shields.eff.up)   -- shields survived the fold
    assert.equals("Steelwing", snap.members[1].shields.eff.item)
  end)

  it("folds the stranger even when every wire source uses a different case", function()
    -- Stranger keyed under the header's caps ("AVOCADO" → normalize →
    -- "Avocado"), capname is "aVocado", and gsb echoes yet another form.
    -- absorb must key the shield transfer off the stranger row's spelling,
    -- not off the self row's canonical name, or the shields are dropped.
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_shield_cleared("AVOCADO", true)
    r.on_shield_up("AVOCADO", "eff", { item = "Steelwing" })
    r.set_self_name("aVocado")
    r.on_status_self("Avocado", 100, 100, 100, 100)

    local snap = r.snapshot()
    assert.equals(1, #snap.members)
    assert.is_true(snap.members[1].is_self)
    assert.is_true(snap.members[1].shields.eff.up)
    assert.equals("Steelwing", snap.members[1].shields.eff.item)
  end)
end)

describe("group roster — verbose `group status` (real captures)", function()
  -- Replays the two real six-member `group status` dumps. In verbose mode
  -- every member (self included) appears in word form, so all lines flow
  -- through on_status_other; the leader's line is marked in the third
  -- person ("She/He is the current leader of the group.") even when the
  -- leader is you. Each row pairs the hp/gp words with the literal line
  -- tail past the first period, exactly as the main.lua trigger captures.
  local function replay(r, rows)
    for _, row in ipairs(rows) do
      r.on_status_other(row[1], row[2], row[3],
        group.tail_marks_leader(row[4]))
    end
  end

  it("marks another member (Kiki) as leader, not self", function()
    local r = group.make()
    r.on_you_joined("boatboat")
    r.set_self_name("Quack")
    replay(r, {
      { "Kiki",  "unhurt", "refreshed",          "    She is the current leader of the group." },
      { "SYa",   "unhurt", "refreshed",          "    Idle: 8:22.  He is too inactive to offer any assistance." },
      { "Mazzy", "unhurt", "slightly fatigued",  "  " },
      { "Utous", "unhurt", "refreshed",          "    Idle: 5:07.  He is too inactive to offer any assistance." },
      { "Quack", "unhurt", "concentrated",       "  " },
      { "Dilbo", "unhurt", "refreshed",          "" },
    })
    assert.is_true(member(r.snapshot(), "Kiki").leader)
    assert.is_false(member(r.snapshot(), "Quack").leader)
    -- Quack is the self row and must not be duplicated.
    assert.equals(6, #r.snapshot().members)
    assert.is_true(r.snapshot().members[1].is_self)
  end)

  it("marks self (Quack) as leader via the third-person phrasing", function()
    local r = group.make()
    r.on_you_joined("boatboat")
    r.set_self_name("Quack")
    replay(r, {
      { "Kiki",  "unhurt", "refreshed", "  " },
      { "SYa",   "unhurt", "refreshed", "    Idle: 6:35.  He is too inactive to offer any assistance." },
      { "Mazzy", "unhurt", "refreshed", "    Idle: 2:36." },
      { "Utous", "unhurt", "refreshed", "    Idle: 12:57.  He is too inactive to offer any assistance." },
      { "Quack", "unhurt", "refreshed", "    She is the current leader of the group." },
      { "Dilbo", "unhurt", "refreshed", "    Idle: 0:33." },
    })
    assert.is_true(member(r.snapshot(), "Quack").leader)
    assert.is_true(r.snapshot().members[1].leader)   -- the self row
    -- Exactly one leader across the whole roster.
    local leaders = 0
    for _, m in ipairs(r.snapshot().members) do
      if m.leader then leaders = leaders + 1 end
    end
    assert.equals(1, leaders)
  end)
end)
