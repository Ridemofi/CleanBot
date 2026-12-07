-- ============================================================
-- spec/professions_spec.lua - Individual/Professions.lua behavior.
-- ============================================================
if not CleanBotNS.CB_BuildProfessionRecipeTree then dofile("Individual/Professions.lua") end
local NS = CleanBotNS

describe("CB_BuildProfessionRecipeTree", function()
    it("builds recipe tree grouped by subType and sorted by difficulty", function()
        local raw = {
            { name = "Rough Dynamite", difficulty = "gray",   subType = "Explosives" },
            { name = "Iron Grenade",   difficulty = "yellow", subType = "Explosives" },
            { name = "Flash Powder",   difficulty = "orange", subType = "Explosives" },
            { name = "Copper Tube",    difficulty = "green",  subType = "Parts" },
            { name = "Copper Mod",     difficulty = "orange", subType = "Parts" },
            { name = "Secret Device",  difficulty = "orange", subType = nil }, -- Miscellaneous category
        }

        local tree = NS.CB_BuildProfessionRecipeTree(raw)
        assert.is_not_nil(tree)
        assert.equals(3, #tree)

        assert.equals("Explosives", tree[1].name)
        assert.equals("Parts", tree[2].name)
        assert.equals("Miscellaneous", tree[3].name)

        assert.equals(3, #tree[1].recipes)
        assert.equals("Flash Powder", tree[1].recipes[1].name)
        assert.equals("orange", tree[1].recipes[1].difficulty)
        assert.equals("Iron Grenade", tree[1].recipes[2].name)
        assert.equals("yellow", tree[1].recipes[2].difficulty)
        assert.equals("Rough Dynamite", tree[1].recipes[3].name)
        assert.equals("gray", tree[1].recipes[3].difficulty)

        assert.equals(2, #tree[2].recipes)
        assert.equals("Copper Mod", tree[2].recipes[1].name)
        assert.equals("orange", tree[2].recipes[1].difficulty)
        assert.equals("Copper Tube", tree[2].recipes[2].name)
        assert.equals("green", tree[2].recipes[2].difficulty)

        assert.equals(1, #tree[3].recipes)
        assert.equals("Secret Device", tree[3].recipes[1].name)
    end)
end)

describe("BotHasTool (Professions.lua)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = {
            artemis = { name = "Artemis" },
        }
    end)

    it("returns true when toolName is empty or nil", function()
        local has = NS.CB_BotHasTool({ botKey = "artemis" }, nil, nil)
        assert.is_true(has)
        local has2 = NS.CB_BotHasTool({ botKey = "artemis" }, "", nil)
        assert.is_true(has2)
    end)

    it("does not crash when entry.inventory contains numeric stats without items table", function()
        CleanBot_PartyBots.artemis.inventory = { bagUsed = 8, bagTotal = 20 }
        local has = NS.CB_BotHasTool({ botKey = "artemis" }, "Blacksmith Hammer", { numAvailable = 0 })
        assert.is_false(has)
    end)

    it("handles non-table elements in inventory gracefully", function()
        CleanBot_PartyBots.artemis.inventory = { items = { 12345, "invalid", true } }
        local has = NS.CB_BotHasTool({ botKey = "artemis" }, "Blacksmith Hammer", { numAvailable = 0 })
        assert.is_false(has)
    end)

    it("returns true when tool is found in inventory.items", function()
        CleanBot_PartyBots.artemis.inventory = {
            items = {
                { itemId = 5956, name = "Blacksmith Hammer" }
            }
        }
        local has = NS.CB_BotHasTool({ botKey = "artemis" }, "Blacksmith Hammer", { numAvailable = 0 })
        assert.is_true(has)
    end)

    it("returns false when entry.inventory is nil", function()
        CleanBot_PartyBots.artemis.inventory = nil
        local has = NS.CB_BotHasTool({ botKey = "artemis" }, "Blacksmith Hammer", { numAvailable = 0 })
        assert.is_false(has)
    end)
end)
