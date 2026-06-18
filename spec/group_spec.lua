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
    r.on_status_self("Bigwig", 30, 120, 5, 20, false)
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

  it("on_status_self flags the self row as leader", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_status_self("Bigwig", 100, 100, 100, 100, true)
    assert.is_true(r.snapshot().members[1].leader)
  end)

  it("on_status_other flags another member as leader", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_status_self("Bigwig", 100, 100, 100, 100, false)
    r.on_status_other("Avocado", "unhurt", "refreshed", true)
    assert.is_false(member(r.snapshot(), "Bigwig").leader)
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)

  it("a status dump resolves to exactly one leader", function()
    local r = group.make()
    r.on_you_joined("turtles")
    r.on_other_joined("Avocado")
    r.on_other_joined("Brodfist")
    -- One full `gsb` pass: self + two others, Brodfist marked leader.
    r.on_status_self("Bigwig", 100, 100, 100, 100, false)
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
    -- Refresh 1: self is leader.
    r.on_status_self("Bigwig", 100, 100, 100, 100, true)
    r.on_status_other("Avocado", "unhurt", "refreshed", false)
    assert.is_true(member(r.snapshot(), "Bigwig").leader)
    -- Refresh 2: leadership handed to Avocado.
    r.on_status_self("Bigwig", 100, 100, 100, 100, false)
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
    r.on_status_self("Bigwig", 100, 100, 100, 100, true)   -- self leads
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
    -- Simulate the main.lua trigger path: status handlers receive the
    -- boolean derived from the captured line tail.
    r.on_status_self("Bigwig", 100, 100, 100, 100,
      group.tail_marks_leader(" (Idle: 0:03)"))         -- not leader
    r.on_status_other("Avocado", "unhurt", "refreshed",
      group.tail_marks_leader(" (Idle: 0:01) (L)"))     -- leader
    assert.is_false(member(r.snapshot(), "Bigwig").leader)
    assert.is_true(member(r.snapshot(), "Avocado").leader)
  end)
end)
