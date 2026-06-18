local shield_store = require("shield_store")

describe("shield_store", function()
  it("default_row reports every shield type down", function()
    local row = shield_store.default_row()
    for _, t in ipairs(shield_store.TYPES) do
      assert.is_table(row[t])
      assert.is_false(row[t].up)
    end
  end)

  it("on_up raises a shield and stores sticky detail fields", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "tpa", { percent = 60, glow = "bright red" })
    local cell = s.snapshot_for("Brodfist").tpa
    assert.is_true(cell.up)
    assert.equals(60, cell.percent)
    assert.equals("bright red", cell.glow)
  end)

  it("detail fields are sticky across detail-free on_up calls", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "tpa", { percent = 60 })
    s.on_up("Brodfist", "tpa", {})            -- no new detail
    assert.equals(60, s.snapshot_for("Brodfist").tpa.percent)
  end)

  it("on_down lowers the shield and wipes detail fields", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "tpa", { percent = 60, glow = "bright red" })
    s.on_down("Brodfist", "tpa")
    local cell = s.snapshot_for("Brodfist").tpa
    assert.is_false(cell.up)
    assert.is_nil(cell.percent)
    assert.is_nil(cell.glow)
  end)

  it("ignores unknown shield types", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "bogus", { percent = 99 })
    assert.is_nil(s.snapshot_for("Brodfist"))
  end)

  it("ignores empty player names", function()
    local s = shield_store.make()
    s.on_up("", "tpa", {})
    assert.is_nil(s.snapshot_for(""))
  end)

  it("on_cleared resets every cell to the empty shape", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "tpa", { percent = 60 })
    s.on_up("Brodfist", "eff", { item = "amulet" })
    s.on_cleared("Brodfist")
    local row = s.snapshot_for("Brodfist")
    for _, t in ipairs(shield_store.TYPES) do
      assert.is_false(row[t].up)
    end
  end)

  it("on_player_left drops the player entirely", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "tpa", { percent = 60 })
    s.on_player_left("Brodfist")
    assert.is_nil(s.snapshot_for("Brodfist"))
  end)

  it("clear wipes all players", function()
    local s = shield_store.make()
    s.on_up("Brodfist", "tpa", {})
    s.on_up("Avocado", "eff", {})
    s.clear()
    assert.is_nil(s.snapshot_for("Brodfist"))
    assert.is_nil(s.snapshot_for("Avocado"))
  end)
end)
