-- ============================================================
-- spec/bridge_spec.lua  —  Tests for Bridge.lua command routing + the serial whisper queue.
--
-- Loads Bridge.lua under the mock and drives its real code paths: the bridge/whisper routing
-- decision (CB_GetBridgeOpcode allowlist + the debug override), and the per-bot serial queue
-- (one request at a time, advancing only after reply-silence). Sends are captured by the mock;
-- the OnUpdate tick is driven via Mock.tick.
-- ============================================================

-- Load once (guarded): re-dofile'ing would re-register the OnUpdate/OnEvent handlers with the
-- mock, and double-firing them would corrupt the queue/tick. Inventory.lua provides
-- CB_ParseItemLine, which Bridge's INV_ITEM handler depends on — load it too so this spec is
-- self-sufficient regardless of spec order.
if not CleanBotNS.CB_ParseItemLine then dofile("Individual/Inventory.lua") end
if not CleanBotNS.CB_EnqueueRequest then dofile("Bridge.lua") end
-- The ROSTER~ handler seeds entries via CB_DefaultCombat/CB_DefaultClassData.
if not CleanBotNS.STRATEGY_MAP   then dofile("Individual/Strategies.lua") end
if not CleanBotNS.SPEC_DPS_TOKEN then dofile("Individual/ClassData.lua") end
if not CleanBotNS.CB_BuildProfessionRecipeTree then dofile("Individual/Professions.lua") end
local NS = CleanBotNS

describe("CB_BridgeAbandonQuest", function()
    before_each(function()
        Mock.reset()
        Mock.party = 1
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.capabilities = {}
        CleanBot_PartyBots = { bot = { name = "Bot" } }
    end)

    local function request(questId, callback)
        NS.CB_BridgeAbandonQuest("Bot", questId, callback)
        return Mock.addon[#Mock.addon].text:match("^RUN~QUEST_ABANDON_TARGET~([^~]+)~Bot~%d+$")
    end

    local function reply(token, name, questId, status, reason, abandoned)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", table.concat({
            "QUEST_ABANDON_TARGET_RESULT", token, name, tostring(questId), status, reason, tostring(abandoned),
        }, "~"))
    end

    it("sends a targeted quest abandonment request without capability gating", function()
        local result
        local token = request(404, function(ok) result = ok end)
        assert.is_not_nil(token)
        assert.equals("RUN~QUEST_ABANDON_TARGET~" .. token .. "~Bot~404", Mock.addon[1].text)
        assert.equals("MBOT", Mock.addon[1].prefix)
        assert.equals("PARTY", Mock.addon[1].channel)
        assert.equals(0, #Mock.whispers)
        assert.is_nil(result)
        reply(token, "Bot", 404, "OK", "OK", 1)
        assert.is_true(result)
    end)

    it("ignores mismatched and malformed result packets", function()
        local calls = 0
        local token = request(404, function() calls = calls + 1 end)
        reply("unrelated", "Bot", 404, "OK", "OK", 1)
        reply(token, "Other", 404, "OK", "OK", 1)
        reply(token, "Bot", 405, "OK", "OK", 1)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUEST_ABANDON_TARGET_RESULT~" .. token)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUEST_ABANDON_TARGET_RESULT~" .. token .. "~Bot~404~OK~OK~1~extra")
        reply(token, "Bot", "4e2", "OK", "OK", 1)
        reply(token, "Bot", 404, "OK", "OK", "1.0")
        assert.equals(0, calls)
        reply(token, "Bot", 404, "OK", "OK", 1)
        assert.equals(1, calls)
    end)

    it("reports decoded server errors without whisper fallback", function()
        local success, reason
        local token = request(404, function(ok, why) success, reason = ok, why end)
        reply(token, "Bot", 404, "ERR", "NOT%20READY", 0)
        assert.is_false(success)
        assert.equals("NOT READY", reason)
        assert.equals(0, #Mock.whispers)
    end)

    it("reports timeout once and ignores subsequent results without whisper fallback", function()
        local results = {}
        local token = request(404, function(ok, why) results[#results + 1] = { ok, why } end)
        Mock.tick((NS.QUERY_TIMEOUT or 10) - 0.1)
        assert.equals(0, #results)
        Mock.tick(0.2)
        assert.same({ { false, "TIMEOUT" } }, results)
        reply(token, "Bot", 404, "OK", "OK", 1)
        Mock.tick(NS.QUERY_TIMEOUT or 10)
        assert.equals(1, #results)
        assert.equals(0, #Mock.whispers)
    end)

    it("invokes the completion callback once for duplicate results and timeout", function()
        local results = {}
        local token = request(404, function(ok, why) results[#results + 1] = { ok, why } end)
        reply(token, "Bot", 404, "OK", "OK", 1)
        reply(token, "Bot", 404, "OK", "OK", 1)
        Mock.tick(NS.QUERY_TIMEOUT or 10)
        assert.same({ { true, "OK" } }, results)
    end)

    it("requires a confirmed abandonment count for successful completion", function()
        local success
        local token = request(404, function(ok) success = ok end)
        reply(token, "Bot", 404, "OK", "OK", 0)
        assert.is_false(success)
    end)

    it("correlates out-of-order results with their pending requests", function()
        local results = {}
        local first = request(404, function(ok) results[404] = ok end)
        local second = request(405, function(ok) results[405] = ok end)
        assert.is_true(first ~= second)
        reply(second, "Bot", 405, "OK", "OK", 1)
        assert.is_true(results[405])
        assert.is_nil(results[404])
        reply(first, "Bot", 404, "ERR", "NO_QUEST", 0)
        assert.is_false(results[404])
        assert.is_true(results[405])
    end)

    it("rejects invalid quest IDs without sending requests", function()
        local results = {}
        local function complete(ok, why) results[#results + 1] = { ok, why } end
        NS.CB_BridgeAbandonQuest("Bot", nil, complete)
        for _, id in ipairs({ 0, -1, 1.5, "invalid" }) do
            NS.CB_BridgeAbandonQuest("Bot", id, complete)
        end
        assert.equals(5, #results)
        for _, result in ipairs(results) do assert.same({ false, "BAD_REQUEST" }, result) end
        assert.equals(0, #Mock.addon)
        assert.equals(0, #Mock.whispers)
        assert.equals(0, #Mock.timers)
    end)
end)

-- Item line as the bot streams it (the "items"/"bank" reply format).
local function itemLine(id, name, count)
    local s = "|cffffffff|Hitem:" .. id .. "|h[" .. name .. "]|h|r"
    return count and (s .. " x" .. count) or s
end

describe("Bridge command routing", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots     = { bot = { name = "Bot" } }
        NS.bridgeState         = "present"
        NS.debugBridgeOverride = nil
        Mock.party             = 1   -- so CB_SendBridge picks the PARTY channel
    end)

    it("dispatches RUN~STRATEGY for combat toggles when bridge is present", function()
        local slot = { name = "Bot", key = "bot" }
        NS.CB_SendStrategyToggle(slot, "co", "+focus")
        assert.equals(1, #Mock.addon)
        assert.equals(0, #Mock.whispers)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~STRATEGY~BOT~Bot~%d+%-strat%-%d+~C~%+focus$"))
        assert.equals("PARTY", Mock.addon[1].channel)
    end)

    it("dispatches RUN~STRATEGY for non-combat toggles with encoded bot name and changes", function()
        local slot = { name = "Bot~Special", key = "bot~special" }
        NS.CB_SendStrategyToggle(slot, "nc", "+food~drink")
        assert.equals(1, #Mock.addon)
        assert.equals(0, #Mock.whispers)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~STRATEGY~BOT~Bot%%7ESpecial~%d+%-strat%-%d+~N~%+food%%7Edrink$"))
    end)

    it("dispatches single RUN~STRATEGY with GROUP scope when slot.isAll is true and bridge is present", function()
        local slot = { isGroup = true, isAll = true }
        NS.CB_SendStrategyToggle(slot, "co", "+focus")
        assert.equals(1, #Mock.addon)
        assert.equals(0, #Mock.whispers)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~STRATEGY~GROUP~~%d+%-strat%-%d+~C~%+focus$"))
        assert.equals("PARTY", Mock.addon[1].channel)
    end)

    it("routes SelfBot strategy toggles via chat when selfBotActive is true", function()
        NS.selfBotActive = true
        local slot = { name = "TestPlayer", key = "testplayer" }
        NS.CB_SendStrategyToggle(slot, "co", "+focus")
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("co +focus,?", Mock.whispers[1].text)
        assert.equals("TestPlayer", Mock.whispers[1].target)
        NS.selfBotActive = false
    end)

    it("dispatches RUN~STRATEGY GROUP and whispers SelfBot when slot.isAll and selfBotActive is true", function()
        NS.selfBotActive = true
        local slot = { isGroup = true, isAll = true }
        NS.CB_SendStrategyToggle(slot, "co", "+focus")
        assert.equals(1, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~STRATEGY~GROUP~~%d+%-strat%-%d+~C~%+focus$"))
        assert.equals("co +focus", Mock.whispers[1].text)
        assert.equals("TestPlayer", Mock.whispers[1].target)
        NS.selfBotActive = false
    end)

    it("sends single group chat command when slot.isAll is true and bridge is absent", function()
        if not NS.CB_SendGroupCommand then dofile("CommandControls.lua") end
        NS.debugBridgeOverride = "absent"
        local slot = { isGroup = true, isAll = true }
        NS.CB_SendStrategyToggle(slot, "co", "+focus")
        assert.equals(0, #Mock.addon)
        assert.equals(0, #Mock.whispers)
        assert.equals(1, #Mock.chat)
        assert.equals("co +focus", Mock.chat[1].text)
        assert.equals("PARTY", Mock.chat[1].channel)
    end)

    it("triggers CB_RequestStates on GROUP ACK and CB_RequestState on BOT ACK", function()
        local requestedGlobal = 0
        local requestedSingle = {}
        local oldReqGlobal = NS.CB_RequestStates
        local oldReqSingle = NS.CB_RequestState
        NS.CB_RequestStates = function() requestedGlobal = requestedGlobal + 1 end
        NS.CB_RequestState  = function(name) requestedSingle[#requestedSingle + 1] = name end

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STRATEGY_ACK~BOT~Bot~123-strat-1~C~1~1~0~OK")
        assert.equals(0, requestedGlobal)
        assert.same({ "Bot" }, requestedSingle)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STRATEGY_ACK~BOT~Bot%7E1~123-strat-2~C~0~0~0~RATE_LIMIT")
        assert.equals(0, requestedGlobal)
        assert.same({ "Bot", "Bot~1" }, requestedSingle)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STRATEGY_ACK~GROUP~~123-strat-3~C~1~1~0~OK")
        assert.equals(1, requestedGlobal)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STRATEGY_ACK~GROUP~~123-strat-4~C~0~0~0~RATE_LIMIT")
        assert.equals(2, requestedGlobal)

        NS.CB_RequestStates = oldReqGlobal
        NS.CB_RequestState  = oldReqSingle
    end)

    it("dispatches BOT scope with target name when slot.isAll is not true", function()
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        local members = {}
        for i = 1, 7 do members[i] = { key = "bot" .. i, name = "Bot" .. i } end
        local slot = { isGroup = true, isAll = false, name = "Bot1", key = "bot1", members = members }
        NS.CB_SendStrategyToggle(slot, "co", "+focus")
        assert.equals(1, #Mock.addon)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~STRATEGY~BOT~Bot1~%S+~C~%+focus$"))
    end)

    it("clears single-bot state request on STATE_END", function()
        NS.bridgeState = "present"
        NS.CB_RequestState("Bot1")
        local sentMsg = Mock.addon[#Mock.addon].text
        local token = sentMsg:match("^GET~STATE~Bot1~(%S+)$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.stateRequests[token])

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_BEGIN~" .. token .. "~Bot1~1~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_ITEM~" .. token .. "~Bot1~C~+focus")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_END~" .. token .. "~Bot1~1~0")
        assert.is_nil(NS.stateRequests[token])
    end)

    it("clears single-bot state request on STATE_ABORT", function()
        NS.bridgeState = "present"
        NS.CB_RequestState("Bot1")
        local sentMsg = Mock.addon[#Mock.addon].text
        local token = sentMsg:match("^GET~STATE~Bot1~(%S+)$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.stateRequests[token])

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_ABORT~" .. token .. "~Bot1~NO_BOT")
        assert.is_nil(NS.stateRequests[token])
    end)

    it("whispers a query (co ?) instead of bridging it", function()
        NS.CB_SendBotCommand("Bot", "co ?")
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("co ?", Mock.whispers[1].text)
        assert.equals("Bot", Mock.whispers[1].target)
    end)

    it("routes wait for attack via chat fallback even when bridge is present", function()
        local slot = { name = "Bot", key = "bot" }
        NS.CB_SendStrategyToggle(slot, "co", "+wait for attack")
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("co +wait for attack,?", Mock.whispers[1].text)
        assert.equals("Bot", Mock.whispers[1].target)
    end)

    it("whispers 'wait for attack time N' rather than bridging it", function()
        NS.CB_SendBotCommand("Bot", "wait for attack time 5")
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("wait for attack time 5", Mock.whispers[1].text)
        assert.equals("Bot", Mock.whispers[1].target)
    end)

    it("whispers a list query (items) rather than bridging it", function()
        NS.CB_SendBotCommand("Bot", "items")
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("items", Mock.whispers[1].text)
    end)
end)

describe("Bridge override gating", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots     = { bot = { name = "Bot" } }
        NS.bridgeState         = "present"
        NS.debugBridgeOverride = nil
        Mock.party             = 1
    end)

    it("forces a whisper when the override is 'absent', even for an allowlisted command", function()
        NS.debugBridgeOverride = "absent"
        NS.CB_SendBotCommand("Bot", "nc +loot")
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("nc +loot", Mock.whispers[1].text)
    end)
end)

describe("Serial whisper queue", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
    end)

    -- Recorder request: appends its tag to `order` when actually sent. No busy flag of its own —
    -- the queue's pump sets wqBusy, so the next won't run until a tick clears it on silence.
    local function recorder(order, tag)
        return function() order[#order + 1] = tag end
    end

    it("runs one request at a time, advancing on reply silence", function()
        local order = {}
        NS.CB_EnqueueRequest("bot", recorder(order, "a"))
        NS.CB_EnqueueRequest("bot", recorder(order, "b"))
        NS.CB_EnqueueRequest("bot", recorder(order, "c"))
        assert.are.same({ "a" }, order)                 -- only the first sent immediately

        Mock.tick(0.6); assert.are.same({ "a", "b" }, order)
        Mock.tick(0.6); assert.are.same({ "a", "b", "c" }, order)
        Mock.tick(0.6); assert.are.same({ "a", "b", "c" }, order)  -- queue drained, no-op
    end)

    it("does not advance before the silence threshold (WHISPER_SILENCE)", function()
        local order = {}
        NS.CB_EnqueueRequest("bot", recorder(order, "a"))
        NS.CB_EnqueueRequest("bot", recorder(order, "b"))
        assert.are.same({ "a" }, order)

        Mock.tick(0.3); assert.are.same({ "a" }, order)        -- 0.3 < 0.5: still busy
        Mock.tick(0.3); assert.are.same({ "a", "b" }, order)   -- cumulative 0.6 ≥ 0.5: advances
    end)

    it("a streaming reply holds the queue open (each line resets the silence timer)", function()
        local order = {}
        NS.CB_EnqueueRequest("bot", recorder(order, "a"))
        NS.CB_EnqueueRequest("bot", recorder(order, "b"))

        Mock.tick(0.4)                                          -- 0.4 < 0.5
        Mock.fireEvent("CHAT_MSG_WHISPER", "a reply line", "Bot")  -- resets the silence timer
        Mock.tick(0.4)                                          -- only 0.4 since the reset
        assert.are.same({ "a" }, order)                        -- held open past 0.8 real time

        Mock.tick(0.4); assert.are.same({ "a", "b" }, order)   -- 0.8 since reset ≥ 0.5: advances
    end)

    it("sends immediately when the bot has no entry yet (discovery probe)", function()
        -- A no-bridge probe whispers "co ?" to a member not yet in CleanBot_PartyBots.
        -- With no per-bot entry to serialize against, the send must still go out (the
        -- regression: it was silently dropped, so no-bridge detection never fired).
        local order = {}
        NS.CB_EnqueueRequest("stranger", recorder(order, "probe"))
        assert.are.same({ "probe" }, order)
    end)
end)

describe("Nearby object collection (whisper)", function()
    local first = "|cffffff00|Hfound:17370383765803652289:177217:|h[Gordok Inner Door]|h|r"
    local second = "|cffffff00|Hfound:17370383765803652290:177217:|h[Gordok Inner Door]|h|r"

    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" }, other = { name = "Other" } }
        NS.debugBridgeOverride = "absent"
    end)

    it("collects prefixed links after the matching bot's header and preserves distinct objects", function()
        local result
        NS.CB_FetchNearbyObjects("Bot", function(objects) result = objects end)
        assert.equals(0, #Mock.addon)
        assert.equals("los gos", Mock.whispers[1].text)
        assert.equals("Bot", Mock.whispers[1].target)
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Game objects ---", "Other")
        Mock.fireEvent("CHAT_MSG_WHISPER", first, "Other")
        Mock.fireEvent("CHAT_MSG_WHISPER", first, "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", "[T] --- Game objects ---", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", "[T] " .. first, "Bot")
        Mock.tick(0.3)
        Mock.fireEvent("CHAT_MSG_WHISPER", "[T] " .. second, "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", "unrelated chatter", "Bot")
        Mock.tick(0.3)
        assert.is_nil(result)
        Mock.tick(0.3)
        assert.same({ first, second }, result)
    end)

    it("returns an empty list when the header arrives without objects", function()
        local result, err
        NS.CB_FetchNearbyObjects("Bot", function(objects, failure) result, err = objects, failure end)
        Mock.fireEvent("CHAT_MSG_WHISPER", "[T] --- Game objects ---", "Bot")
        Mock.tick(0.6)
        assert.same({}, result)
        assert.is_nil(err)
    end)

    it("times out without a header, releases the queue and ignores late responses", function()
        local calls, err = 0, nil
        NS.CB_FetchNearbyObjects("Bot", function(objects, failure)
            calls, err = calls + 1, failure
            assert.is_nil(objects)
        end)
        NS.CB_SendBotCommand("Bot", "stats")
        Mock.tick(0.3)
        assert.equals(0, calls)
        assert.equals(1, #Mock.whispers)
        Mock.tick(0.3)
        assert.equals(1, calls)
        assert.equals("Nearby object search timed out.", err)
        assert.equals("stats", Mock.whispers[2].text)
        assert.is_nil(CleanBot_PartyBots.bot.nearbyObjects)
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Game objects ---", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", first, "Bot")
        Mock.tick(0.6)
        assert.equals(1, calls)
    end)

    it("keeps a streaming list and the queue open beyond five seconds", function()
        local result
        NS.CB_FetchNearbyObjects("Bot", function(objects) result = objects end)
        NS.CB_SendBotCommand("Bot", "stats")
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Game objects ---", "Bot")
        for i = 1, 20 do
            Mock.tick(0.3)
            Mock.fireEvent("CHAT_MSG_WHISPER", first, "Bot")
            assert.is_nil(result)
            assert.equals(1, #Mock.whispers)
        end
        Mock.tick(0.3)
        assert.is_nil(result)
        Mock.tick(0.3)
        assert.equals(20, #result)
        assert.equals(first, result[20])
        assert.equals("stats", Mock.whispers[2].text)
    end)

    it("starts the silence timer when the queued query is actually sent", function()
        NS.CB_SendBotCommand("Bot", "co ?")
        local calls = 0
        NS.CB_FetchNearbyObjects("Bot", function() calls = calls + 1 end)
        Mock.tick(2)
        assert.equals("los gos", Mock.whispers[2].text)
        assert.equals(0, calls)
        Mock.tick(0.3)
        assert.equals(0, calls)
        Mock.tick(0.3)
        assert.equals(1, calls)
    end)

    it("separates the results of consecutive queued object queries", function()
        local results = {}
        local function collect(objects) results[#results + 1] = objects end
        NS.CB_FetchNearbyObjects("Bot", collect)
        NS.CB_FetchNearbyObjects("Bot", collect)
        assert.equals(1, #Mock.whispers)
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Game objects ---", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", first, "Bot")
        Mock.tick(0.6)
        assert.same({ { first } }, results)
        assert.equals("los gos", Mock.whispers[2].text)
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Game objects ---", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", second, "Bot")
        Mock.tick(0.6)
        assert.same({ { first }, { second } }, results)
    end)
end)

describe("Bridge addon packets (CHAT_MSG_ADDON)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots     = { bot = { name = "Bot", awaitingInventory = true } }
        NS.bridgeState         = "present"
        NS.debugBridgeOverride = nil
    end)

    it("populates inventory from an INV_BEGIN/ITEM/SUMMARY/END burst", function()
        local e = CleanBot_PartyBots.bot
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BEGIN~Bot~inv")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_ITEM~Bot~tok~|cffffffff|Hitem:6948|h[Hearthstone]|h|r")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_ITEM~Bot~tok~|cffffffff|Hitem:2589|h[Linen]|h|r x20")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_SUMMARY~Bot~tok~5~30~10~4~16")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_END~Bot")

        assert.equals(2,  #e.inventory.items)
        assert.equals(20, e.inventory.items[2].count)
        assert.equals(5,  e.money.gold)
        assert.equals(16, e.inventory.bagTotal)
        assert.equals(4,  e.inventory.bagUsed)
        assert.is_false(e.awaitingInventory)   -- INV_END landed
    end)

    it("ignores packets with a non-MBOT prefix", function()
        local e = CleanBot_PartyBots.bot
        Mock.fireEvent("CHAT_MSG_ADDON", "OTHER", "INV_BEGIN~Bot~inv")
        assert.is_nil(e.inventory)
    end)

    it("ignores inbound data packets while the override forces 'absent'", function()
        local e = CleanBot_PartyBots.bot
        NS.debugBridgeOverride = "absent"
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BEGIN~Bot~inv")
        assert.is_nil(e.inventory)   -- the no-bridge guard dropped it
    end)

    it("seeds every bot from a multi-record ROSTER~ payload with its class", function()
        CleanBot_PartyBots = {}
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT",
            "ROSTER~Botone,8,80,571,1,100,95;Bottwo,6,80,571,1,100,0")

        local one, two = CleanBot_PartyBots.botone, CleanBot_PartyBots.bottwo
        assert.is_not_nil(one)
        assert.is_not_nil(two)   -- the regression: only the first record was parsed
        assert.equals("Botone", one.name)
        assert.equals("MAGE", one.class)          -- class id 8
        assert.equals("DEATHKNIGHT", two.class)   -- class id 6
        assert.is_not_nil(one.combat)             -- defaults seeded
    end)

    it("stores quest id, status, and the URL-decoded name from a QUESTS burst", function()
        local e = CleanBot_PartyBots.bot
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUESTS_BEGIN~Bot~tok~all")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUESTS_ITEM~Bot~tok~all~I~404~The%20Missing%20Diplomat")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUESTS_END~Bot~tok~all")

        assert.equals(1, #e.quests)
        assert.equals(404, e.quests[1].id)
        assert.equals("I", e.quests[1].status)
        assert.equals("The Missing Diplomat", e.quests[1].name)
    end)

    it("does not store the id-repeated name field the current bridge sends", function()
        -- MultiBotBridge fills the name field with to_string(questId); treating that as
        -- a title would make Abandon send "drop 404", which matches nothing server-side.
        local e = CleanBot_PartyBots.bot
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUESTS_BEGIN~Bot~tok~all")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUESTS_ITEM~Bot~tok~all~I~404~404")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "QUESTS_END~Bot~tok~all")

        assert.equals(404, e.quests[1].id)
        assert.is_nil(e.quests[1].name)
    end)

    it("HELLO_ACK flips bridgeState to present and ends the login phase", function()
        NS.bridgeReady      = false
        NS.bridgeState      = "unknown"
        NS.loginPhaseActive = true
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "HELLO_ACK~1")

        assert.is_true(NS.bridgeReady)
        assert.equals("present", NS.bridgeState)
        assert.is_false(NS.loginPhaseActive)
        assert.equals("HELLO_ACK~1", NS.lastHelloAck)
    end)

    it("HELLO_ACK is processed even when the override forces 'absent'", function()
        NS.bridgeReady         = false
        NS.bridgeState         = "unknown"
        NS.debugBridgeOverride = "absent"
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "HELLO_ACK~2")
        assert.is_true(NS.bridgeReady)   -- lifecycle packet runs above the no-bridge guard
    end)
end)

describe("Quest list collection (whisper)", function()
    before_each(function() Mock.reset() end)

    -- Quest reply line carrying a |Hquest:ID:…| link, as the bot streams it.
    local function questLine(id, name)
        return "|cffffff00|Hquest:" .. id .. ":70|h[" .. name .. "]|h|r"
    end

    it("routes quest lines by section header and finalizes on the summary line", function()
        local e = { name = "Bot", quests = {}, awaitingQuests = true, questStaging = {}, questStatus = "I" }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Incompleted ---", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", questLine(101, "Wolves"), "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Completed ---", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", questLine(202, "Errand"), "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", "--- Summary --- Total: 2", "Bot")  -- terminator

        assert.equals(2, #e.quests)
        assert.equals(101, e.quests[1].id)
        assert.equals("I", e.quests[1].status)
        assert.equals("Wolves", e.quests[1].name)   -- link title, needed by Abandon ("drop <name>")
        assert.equals(202, e.quests[2].id)
        assert.equals("C", e.quests[2].status)
        assert.is_false(e.awaitingQuests)
    end)

    it("keeps the stale quest list when the reply never arrives (wipe guard)", function()
        local e = { name = "Bot", quests = { { id = 999, status = "I" } },
                    awaitingQuests = true, questStaging = {}, questReplyArrived = false,
                    questStatus = "I" }
        CleanBot_PartyBots = { bot = e }

        Mock.tick(0.6)   -- silence timeout fires with empty staging

        assert.equals(1, #e.quests)
        assert.equals(999, e.quests[1].id)
        assert.is_false(e.awaitingQuests)
        assert.is_nil(e.questStaging)
    end)

    it("treats a title containing 'Complete' as a quest, not a section header", function()
        local e = { name = "Bot", quests = {}, awaitingQuests = true, questStaging = {}, questStatus = "I" }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", questLine(303, "Complete the Ritual"), "Bot")
        assert.equals(1, #e.questStaging)
        assert.equals("I", e.questStaging[1].status)   -- stayed Incomplete; link matched first
    end)
end)

describe("Reconcile debounce (coalescing)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.botInventoryFrames.bot = { IsShown = function() return true end }  -- "open" inventory
        NS.botBankFrames.bot      = nil                                        -- bank closed
    end)

    it("coalesces a burst of reconciles into a single fetch", function()
        local realFetch = NS.CB_FetchInventory
        local calls = 0
        NS.CB_FetchInventory = function() calls = calls + 1 end

        NS.CB_ScheduleReconcile("bot", "Bot")
        NS.CB_ScheduleReconcile("bot", "Bot")
        NS.CB_ScheduleReconcile("bot", "Bot")
        assert.equals(0, calls)              -- nothing fires until the debounce delay elapses
        Mock.tick(NS.RECONCILE_DELAY + 0.1)  -- all timers due; only the latest gen runs

        NS.CB_FetchInventory      = realFetch   -- restore before asserting
        NS.botInventoryFrames.bot = nil

        assert.equals(1, calls)
    end)
end)

describe("Whisper reply routing", function()
    before_each(function()
        Mock.reset()
    end)

    it("routes item lines to the section named by the last header (no cross-contamination)", function()
        local e = { name = "Bot", inventory = { items = {} }, bank = { items = {} },
                    awaitingInventory = true, invStaging = {},
                    awaitingBank = true, bankStaging = {} }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "=== Inventory ===", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", itemLine(111, "Inv One"), "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", "=== Bank ===", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", itemLine(222, "Bank One"), "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", itemLine(333, "Bank Two", 3), "Bot")

        assert.equals(1, #e.invStaging)
        assert.equals(2, #e.bankStaging)
        assert.is_true(e.invReplyArrived)
        assert.is_true(e.bankReplyArrived)
        assert.equals(3, e.bankStaging[2].count)
    end)

    it("finalizes a bank reply into bank.items on silence", function()
        local e = { name = "Bot", bank = { items = {} }, awaitingBank = true, bankStaging = {} }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "=== Bank ===", "Bot")
        Mock.fireEvent("CHAT_MSG_WHISPER", itemLine(222, "Bank One"), "Bot")
        Mock.tick(0.6)

        assert.equals(1, #e.bank.items)
        assert.is_false(e.awaitingBank)
        assert.is_nil(e.bankStaging)
    end)

    it("keeps the stale list when a reply never arrives (wipe guard)", function()
        local e = { name = "Bot", bank = { items = { { link = "KEEP", count = 1 } } },
                    awaitingBank = true, bankStaging = {}, bankReplyArrived = false }
        CleanBot_PartyBots = { bot = e }

        Mock.tick(0.6)   -- silence, but no reply ever arrived

        assert.equals(1, #e.bank.items)
        assert.equals("KEEP", e.bank.items[1].link)
        assert.is_false(e.awaitingBank)
    end)
end)

describe("Stats reply parsing", function()
    before_each(function() Mock.reset() end)

    it("parses money, bag totals (free→used), and clears awaitingMoney", function()
        local e = { name = "Bot", inventory = { items = {} }, awaitingMoney = true }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "5g 30s 10c, 12/16 Bag, 87% (5g 24s) Dur, 45/67% XP", "Bot")

        assert.equals(5,  e.money.gold)
        assert.equals(30, e.money.silver)
        assert.equals(10, e.money.copper)
        assert.equals(16, e.inventory.bagTotal)
        assert.equals(4,  e.inventory.bagUsed)   -- 16 total - 12 free
        assert.is_false(e.awaitingMoney)
    end)

    it("does not read the repair cost as coins when a denomination is missing", function()
        local e = { name = "Bot", inventory = { items = {} }, awaitingMoney = true }
        CleanBot_PartyBots = { bot = e }

        -- Broke-ish bot: wallet is 50s only; the repair cost (2g 30s 5c) is money-formatted.
        Mock.fireEvent("CHAT_MSG_WHISPER", "50s, 12/16 Bag, 87% (2g 30s 5c) Dur, 45/67% XP", "Bot")

        assert.equals(0,  e.money.gold)     -- must NOT pick up the repair cost's 2g
        assert.equals(50, e.money.silver)
        assert.equals(0,  e.money.copper)   -- must NOT pick up the repair cost's 5c
    end)
end)

describe("Formation reply parsing", function()
    before_each(function() Mock.reset() end)

    it("caches the formation token from a color-coded 'Formation:' whisper", function()
        local e = { name = "Bot" }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "Formation: |cff00ff00arrow", "Bot")

        assert.equals("arrow", e.formation)   -- color codes stripped, lowercased
    end)

    it("leaves formation unset for an unrelated whisper", function()
        local e = { name = "Bot" }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "just chatting", "Bot")

        assert.is_nil(e.formation)
    end)
end)

describe("Loot strategy reply parsing", function()
    before_each(function() Mock.reset() end)

    it("caches the loot mode from an 'll ?' / 'Loot strategy:' whisper", function()
        local e = { name = "Bot" }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "Loot strategy: |cff00ff00disenchant", "Bot")

        assert.equals("disenchant", e.lootStrategy)  -- color codes stripped, lowercased
    end)

    it("leaves lootStrategy unset for an unrelated whisper", function()
        local e = { name = "Bot" }
        CleanBot_PartyBots = { bot = e }

        Mock.fireEvent("CHAT_MSG_WHISPER", "just chatting", "Bot")

        assert.is_nil(e.lootStrategy)
    end)
end)

describe("Bridge single sell (ITEM_SELL)", function()
    local link = "|cffffffff|Hitem:1234|h[Grey Thing]|h|r"
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        Mock.party = 1
    end)

    it("sends RUN~ITEM_SELL V2 with exact coordinates and guidCounter when present", function()
        local cell = { bag = 0, slot = 5, itemId = 1234, count = 2, guid = "18446744073709551615", itemLink = link }
        assert.is_true(NS.CB_BridgeSellItem("bot", "Bot", link, cell))
        assert.equals(1, #Mock.addon)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~ITEM_SELL~Bot~[^~]+~0~5~1234~2~18446744073709551615$"))
        assert.equals(0, #Mock.whispers)
    end)

    it("returns false without coordinates or guid when present (no whisper fallback)", function()
        assert.is_false(NS.CB_BridgeSellItem("bot", "Bot", link, {}))
        assert.is_false(NS.CB_BridgeSellItem("bot", "Bot", link, { bag = 0, slot = 5, itemId = 1234, count = 1, itemLink = link }))
        assert.equals(0, #Mock.addon)
        assert.equals(0, #Mock.whispers)
    end)

    it("whispers s <link> when bridge is absent", function()
        NS.bridgeState = "absent"
        local cell = { bag = 0, slot = 5, itemId = 1234, count = 1, itemLink = link }
        assert.is_true(NS.CB_BridgeSellItem("bot", "Bot", link, cell))
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
    end)
end)

describe("Vendor sell sounds", function()
    local realPlay = NS.CB_PlaySellSound
    local sounds
    before_each(function()
        NS.CB_PlaySellSound = realPlay
        NS.groupSellPending = nil
        NS.bulkSellPending = {}
        Mock.reset()
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        Mock.party = 1
        sounds = 0
        NS.CB_PlaySellSound = function() sounds = sounds + 1 end
    end)

    it("plays one coin on single-sell OK", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_SELL~Bot~tok1~OK~OK~0~5~1234~1")
        assert.equals(1, sounds)
    end)

    it("stays silent on single-sell ERR", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_SELL~Bot~tok1~ERR~VENDOR_NOT_FOUND~0~5~1234~0")
        assert.equals(0, sounds)
    end)

    it("reconciles all INVENTORY_ITEM_* ACKs on OK and ERR, playing sound only on SELL OK", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        local reconciled = {}
        local oldReconcile = NS.CB_ScheduleReconcile
        NS.CB_ScheduleReconcile = function(key, name)
            reconciled[#reconciled + 1] = key .. ":" .. name
        end

        for _, opcode in ipairs({ "INVENTORY_ITEM_EQUIP", "INVENTORY_ITEM_USE", "INVENTORY_ITEM_DESTROY", "INVENTORY_ITEM_SELL" }) do
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", opcode .. "~Bot~tok1~OK~OK~0~5~1234")
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", opcode .. "~Bot~tok2~ERR~FAILED~0~5~1234")
        end

        NS.CB_ScheduleReconcile = oldReconcile
        assert.equals(1, sounds)
        assert.equals(8, #reconciled)
    end)

    it("plays one coin on single-bot bulk sell OK with items", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.CB_BridgeBulkSell("bot", "Bot")
        assert.equals(1, #Mock.addon)
        local sentMsg = Mock.addon[1].text
        local tok = strmatch(sentMsg, "^RUN~ITEM_ACTION~Bot~([^~]+)~SELL_GREY~0~0~V2$")
        assert.is_not_nil(tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~Bot~" .. tok .. "~SELL_GREY~0~OK~OK~3")
        assert.equals(1, sounds)
    end)

    it("plays coin and prints sold count + error notice on partial SELL_GREY ERR", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        local printed = {}
        local oldPrint = NS.CB_Print
        NS.CB_Print = function(msg) printed[#printed + 1] = msg end

        NS.CB_BridgeBulkSell("bot", "Bot")
        local tok = strmatch(Mock.addon[1].text, "^RUN~ITEM_ACTION~Bot~([^~]+)~SELL_GREY~0~0~V2$")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~Bot~" .. tok .. "~SELL_GREY~0~ERR~MONEY_LIMIT~2")

        NS.CB_Print = oldPrint
        assert.equals(1, sounds)
        assert.equals(2, #printed)
        assert.is_not_nil(printed[1]:find("2 grey item", 1, true))
        assert.is_not_nil(printed[2]:find("gold cap", 1, true))
    end)

    it("prints SALE_UNVERIFIED and keeps SOURCE_STALE silent on single-sell ERR", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        local printed = {}
        local oldPrint = NS.CB_Print
        NS.CB_Print = function(msg) printed[#printed + 1] = msg end

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_SELL~Bot~tok1~ERR~SALE_UNVERIFIED~0~5~1234~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_SELL~Bot~tok2~ERR~SOURCE_STALE~0~5~1234~0")

        NS.CB_Print = oldPrint
        assert.equals(0, sounds)
        assert.equals(1, #printed)
        assert.equals("Bot: SALE_UNVERIFIED", printed[1])
    end)

    it("stays silent on single-bot bulk sell OK with 0 items", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.CB_BridgeBulkSell("bot", "Bot")
        local sentMsg = Mock.addon[1].text
        local tok = strmatch(sentMsg, "RUN~ITEM_ACTION~Bot~([^~]+)~SELL_GREY")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~Bot~" .. tok .. "~SELL_GREY~0~OK~OK~0")
        assert.equals(0, sounds)
    end)

    it("stays silent on single-bot bulk sell ERR", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.CB_BridgeBulkSell("bot", "Bot")
        local sentMsg = Mock.addon[1].text
        local tok = strmatch(sentMsg, "RUN~ITEM_ACTION~Bot~([^~]+)~SELL_GREY")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~Bot~" .. tok .. "~SELL_GREY~0~ERR~VENDOR_NOT_FOUND~0")
        assert.equals(0, sounds)
    end)

    it("plays once when every group SELL_GREY reply lands", function()
        Mock.party = 2
        Mock.roster = { party1 = "BotA", party2 = "BotB" }
        CleanBot_PartyBots = { bota = { name = "BotA" }, botb = { name = "BotB" } }
        NS.CB_BridgeGroupBulkSell()
        assert.equals(2, #Mock.addon)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotA~t1~SELL_GREY~0~OK~OK~3")
        assert.equals(0, sounds)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotB~t2~SELL_GREY~0~OK~OK~2")
        assert.equals(1, sounds)
    end)

    it("plays once on timeout with partial replies and ignores late stragglers", function()
        Mock.party = 2
        Mock.roster = { party1 = "BotA", party2 = "BotB" }
        CleanBot_PartyBots = { bota = { name = "BotA" }, botb = { name = "BotB" } }
        NS.CB_BridgeGroupBulkSell()
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotA~t1~SELL_GREY~0~OK~OK~3")
        Mock.tick(4.1)
        assert.equals(1, sounds)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotB~t2~SELL_GREY~0~OK~OK~2")
        assert.equals(1, sounds)
    end)

    it("plays once when group SELL_GREY has partial ERR with moved > 0", function()
        Mock.party = 2
        Mock.roster = { party1 = "BotA", party2 = "BotB" }
        CleanBot_PartyBots = { bota = { name = "BotA" }, botb = { name = "BotB" } }
        NS.CB_BridgeGroupBulkSell()
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~ITEM_ACTION~BotA~[^~]+~SELL_GREY~0~0~V2$"))
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotA~t1~SELL_GREY~0~ERR~MONEY_LIMIT~2")
        assert.equals(0, sounds)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotB~t2~SELL_GREY~0~OK~OK~0")
        assert.equals(1, sounds)
    end)

    it("stays silent when nobody sold anything", function()
        Mock.party = 2
        Mock.roster = { party1 = "BotA", party2 = "BotB" }
        CleanBot_PartyBots = { bota = { name = "BotA" }, botb = { name = "BotB" } }
        NS.CB_BridgeGroupBulkSell()
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotA~t1~SELL_GREY~0~OK~OK~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~BotB~t2~SELL_GREY~0~OK~OK~0")
        assert.equals(0, sounds)
    end)
end)

describe("Bridge item action reconciliation", function()
    before_each(function()
        Mock.reset()
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.withdrawPending = {}
        Mock.party = 1
    end)

    it("defers bridge reconcile until ACK for use, destroy, sell, withdraw, and equip", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        local link = "|cffffffff|Hitem:1234|h[Item]|h|r"
        local cell = { bag = 0, slot = 5, itemId = 1234, count = 1, itemLink = link }
        local calls, fetches = 0, 0
        local oldReconcile = NS.CB_ScheduleReconcile
        local oldFetch = NS.CB_FetchInventory
        NS.CB_ScheduleReconcile = function() calls = calls + 1 end
        NS.CB_FetchInventory = function() fetches = fetches + 1 end

        NS.CB_BridgeUseItem("bot", "Bot", link, cell)
        NS.CB_BridgeDestroyItem("bot", "Bot", link, cell)
        NS.CB_BridgeSellItem("bot", "Bot", link, cell)
        NS.CB_BridgeWithdrawItem("bot", "Bot", link, 1)
        NS.CB_BridgeEquipItem("bot", "Bot", link, cell)
        Mock.tick(2.0)

        NS.CB_ScheduleReconcile = oldReconcile
        NS.CB_FetchInventory = oldFetch
        assert.equals(0, calls)
        assert.equals(0, fetches)
    end)

    it("queues equip refresh on INVENTORY_ITEM_EQUIP OK and ERR for selected bot only", function()
        CleanBot_PartyBots = { bot = { name = "Bot" }, other = { name = "Other" } }
        local refreshed = {}
        local oldRefresh = NS.CB_QueueEquipRefresh
        local oldSelected = NS.selectedBotKey
        local oldTabList = NS.tabList
        NS.selectedBotKey = "bot"
        NS.tabList = { { key = "bot", unit = "party1" }, { key = "other", unit = "party2" } }
        NS.CB_QueueEquipRefresh = function(list)
            refreshed[#refreshed + 1] = list[1].key .. ":" .. list[1].unit
        end

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_EQUIP~Bot~t1~OK~OK~0~5~16")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_EQUIP~Bot~t2~ERR~FAILED~0~5~16")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_EQUIP~Other~t3~OK~OK~0~5~16")

        NS.CB_QueueEquipRefresh = oldRefresh
        NS.selectedBotKey = oldSelected
        NS.tabList = oldTabList
        assert.same({ "bot:party1", "bot:party1" }, refreshed)
    end)

    it("rejects itemId <= 0 in bridge exact item actions and equip without sending", function()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        local badCell = { bag = 0, slot = 5, itemId = 0, count = 1, itemLink = "invalid" }
        assert.is_false(NS.CB_BridgeUseItem("bot", "Bot", "invalid", badCell))
        assert.is_false(NS.CB_BridgeDestroyItem("bot", "Bot", "invalid", badCell))
        assert.is_false(NS.CB_BridgeSellItem("bot", "Bot", "invalid", badCell))
        assert.is_false(NS.CB_BridgeEquipItem("bot", "Bot", "invalid", badCell))
        assert.equals(0, #Mock.addon)
    end)

    it("decodes URL-encoded bot names in INVENTORY_ITEM_* ACKs", function()
        CleanBot_PartyBots = { ["bot~1"] = { name = "Bot~1" } }
        local reconciled = {}
        local oldReconcile = NS.CB_ScheduleReconcile
        NS.CB_ScheduleReconcile = function(key, name)
            reconciled[#reconciled + 1] = { key = key, name = name }
        end

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_SELL~Bot%7E1~tok1~OK~OK~0~5~1234~1")

        NS.CB_ScheduleReconcile = oldReconcile
        assert.same({ { key = "bot~1", name = "Bot~1" } }, reconciled)
    end)
end)

describe("Bridge bank withdraw (ITEM_ACTION BANK_WITHDRAW)", function()
    local link = "|cffffffff|Hitem:5678|h[Bank Thing]|h|r"
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.withdrawPending = {}
        Mock.party = 1
    end)

    it("sends RUN~ITEM_ACTION BANK_WITHDRAW matched by itemId+count when present", function()
        assert.is_true(NS.CB_BridgeWithdrawItem("bot", "Bot", link, 3))
        assert.equals(1, #Mock.addon)
        assert.is_true(Mock.addon[1].text:find("RUN~ITEM_ACTION~Bot~", 1, true) == 1)
        assert.is_true(Mock.addon[1].text:find("~BANK_WITHDRAW~5678~3", 1, true) ~= nil)
        assert.equals(0, #Mock.whispers)
    end)

    it("returns false for a bad link when present (no whisper)", function()
        assert.is_false(NS.CB_BridgeWithdrawItem("bot", "Bot", "nonsense", 1))
        assert.equals(0, #Mock.addon)
        assert.equals(0, #Mock.whispers)
    end)

    it("returns false when bridge is absent (caller whispers)", function()
        NS.bridgeState = "absent"
        assert.is_false(NS.CB_BridgeWithdrawItem("bot", "Bot", link, 1))
        assert.equals(0, #Mock.addon)
    end)

    it("clears the pending token on OK", function()
        NS.CB_BridgeWithdrawItem("bot", "Bot", link, 1)
        local sentMsg = Mock.addon[1].text
        local tok = strmatch(sentMsg, "RUN~ITEM_ACTION~Bot~([^~]+)~BANK_WITHDRAW")
        assert.is_not_nil(tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INVENTORY_ITEM_ACTION~Bot~" .. tok .. "~BANK_WITHDRAW~5678~OK~OK~1")
        assert.is_nil(NS.withdrawPending[tok])
    end)
end)

describe("Bridge bank fetch (GET~BANK and BANK_* packets)", function()
    local rawLine = "|cffffffff|Hitem:5678|h[Bank Thing]|h|r x3"

    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.pendingBankRequests = {}
        Mock.party = 1
    end)

    it("collects BANK_BEGIN / BANK_ITEM / BANK_END into entry.bank.items and clears pending token", function()
        NS.CB_FetchBank("bot", "Bot")
        assert.equals(1, #Mock.addon)
        local tok = strmatch(Mock.addon[1].text, "^GET~BANK~Bot~([^~]+)$")
        assert.is_not_nil(tok)
        assert.is_true(CleanBot_PartyBots.bot.awaitingBank)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_BEGIN~Bot~" .. tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_ITEM~Bot~" .. tok .. "~" .. NS.CB_UrlEncode(rawLine))
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_END~Bot~" .. tok)

        assert.is_nil(NS.pendingBankRequests[tok])
        assert.is_false(CleanBot_PartyBots.bot.awaitingBank)
        assert.equals(1, #CleanBot_PartyBots.bot.bank.items)
        assert.equals(3, CleanBot_PartyBots.bot.bank.items[1].count)
    end)

    it("preserves previous bank items when BANK_ERROR arrives before BANK_END", function()
        local prev = { { link = "|cffffffff|Hitem:1111|h[Old]|h|r", count = 1 } }
        CleanBot_PartyBots.bot.bank = { items = prev }

        NS.CB_FetchBank("bot", "Bot")
        local tok = strmatch(Mock.addon[1].text, "^GET~BANK~Bot~([^~]+)$")

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_BEGIN~Bot~" .. tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_ERROR~Bot~" .. tok .. "~RATE_LIMIT")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_END~Bot~" .. tok)

        assert.is_nil(NS.pendingBankRequests[tok])
        assert.is_false(CleanBot_PartyBots.bot.awaitingBank)
        assert.equals(prev, CleanBot_PartyBots.bot.bank.items)
    end)

    it("ignores BANK_ITEM packets with an unknown token", function()
        NS.CB_FetchBank("bot", "Bot")
        local tok = strmatch(Mock.addon[1].text, "^GET~BANK~Bot~([^~]+)$")

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_BEGIN~Bot~" .. tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_ITEM~Bot~wrong-tok~" .. NS.CB_UrlEncode(rawLine))
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "BANK_END~Bot~" .. tok)

        assert.equals(0, #CleanBot_PartyBots.bot.bank.items)
    end)
end)

describe("Bridge inventory V2 (GET~INVENTORY_V2)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.pendingInvRequests = {}
        Mock.party = 1
    end)

    it("commits bags, items with decimal guid, keyring-excluded bagUsed, and money on INV_EXACT_END", function()
        NS.CB_FetchInventory("bot", "Bot")
        assert.equals(1, #Mock.addon)
        local tok = strmatch(Mock.addon[1].text, "^GET~INVENTORY_V2~Bot~([^~]+)$")
        assert.is_not_nil(tok)
        assert.is_true(CleanBot_PartyBots.bot.awaitingInventory)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_BEGIN~Bot~" .. tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~BACKPACK~255~23~16~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~BAG~19~0~20~4500")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~BAG~20~0~0~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~BAG~21~0~0~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~BAG~22~0~0~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~KEYRING~255~86~32~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_ITEM_LOC~Bot~" .. tok .. "~19~0~1234~3~1~18446744073709551615~15~2~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_ITEM_LOC~Bot~" .. tok .. "~255~86~9999~1~0~42~13~1~1")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_TOTALS~Bot~" .. tok .. "~12345~6~2")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_END~Bot~" .. tok)

        local bot = CleanBot_PartyBots.bot
        assert.is_nil(NS.pendingInvRequests[tok])
        assert.is_false(bot.awaitingInventory)
        assert.equals(2, #bot.inventory.items)
        assert.equals("18446744073709551615", bot.inventory.items[1].guid)
        assert.equals(36, bot.inventory.bagTotal)
        assert.equals(1, bot.inventory.bagUsed)
        assert.equals(1, bot.money.gold)
        assert.equals(23, bot.money.silver)
        assert.equals(45, bot.money.copper)
    end)

    it("preserves previous items when INV_EXACT_ERROR reports INCOMPLETE", function()
        local prev = { { link = "|cffffffff|Hitem:1111|h[Old]|h|r", count = 1 } }
        CleanBot_PartyBots.bot.inventory = { items = prev }

        NS.CB_FetchInventory("bot", "Bot")
        local tok = strmatch(Mock.addon[1].text, "^GET~INVENTORY_V2~Bot~([^~]+)$")

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_BEGIN~Bot~" .. tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_ITEM_LOC~Bot~" .. tok .. "~19~0~1234~1~0~77~15~0~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_ERROR~Bot~" .. tok .. "~INCOMPLETE")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_END~Bot~" .. tok)

        assert.is_nil(NS.pendingInvRequests[tok])
        assert.is_false(CleanBot_PartyBots.bot.awaitingInventory)
        assert.equals(prev, CleanBot_PartyBots.bot.inventory.items)
    end)

    it("preserves previous items when INV_TOTALS bagRecords or itemCount mismatches", function()
        local prev = { { link = "|cffffffff|Hitem:1111|h[Old]|h|r", count = 1 } }
        CleanBot_PartyBots.bot.inventory = { items = prev }

        NS.CB_FetchInventory("bot", "Bot")
        local tok = strmatch(Mock.addon[1].text, "^GET~INVENTORY_V2~Bot~([^~]+)$")

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_BEGIN~Bot~" .. tok)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_BAG~Bot~" .. tok .. "~BACKPACK~255~23~16~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_TOTALS~Bot~" .. tok .. "~500~6~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_END~Bot~" .. tok)

        assert.is_nil(NS.pendingInvRequests[tok])
        assert.is_false(CleanBot_PartyBots.bot.awaitingInventory)
        assert.equals(prev, CleanBot_PartyBots.bot.inventory.items)
    end)

    it("ignores 0.5s whisper silence on bridge path and clears after 2.5s safety timeout", function()
        NS.CB_FetchInventory("bot", "Bot")
        local tok = strmatch(Mock.addon[1].text, "^GET~INVENTORY_V2~Bot~([^~]+)$")

        Mock.tick(0.6)
        assert.is_true(CleanBot_PartyBots.bot.awaitingInventory)
        assert.is_not_nil(NS.pendingInvRequests[tok])

        Mock.tick(2.0)
        assert.is_nil(NS.pendingInvRequests[tok])
        assert.is_false(CleanBot_PartyBots.bot.awaitingInventory)
    end)
end)

describe("Bridge bank deposit (RUN~ITEM_DEPOSIT_EXACT and ITEM_DEPOSIT_EXACT~)", function()
    local cell = { bag = 1, slot = 4, itemId = 5678, count = 2, itemLink = "|cffffffff|Hitem:5678|h[Ore]|h|r" }

    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = { bot = { name = "Bot" }, ["bot~1"] = { name = "Bot~1" } }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        Mock.party = 1
    end)

    it("sends RUN~ITEM_DEPOSIT_EXACT with exact coordinates for BANK_DEPOSIT and GBANK_DEPOSIT", function()
        assert.is_true(NS.CB_BridgeDepositItem("Bot", "BANK_DEPOSIT", cell))
        assert.is_true(NS.CB_BridgeDepositItem("Bot", "GBANK_DEPOSIT", cell))
        assert.equals(2, #Mock.addon)
        assert.is_not_nil(strmatch(Mock.addon[1].text, "^RUN~ITEM_DEPOSIT_EXACT~Bot~[^~]+~BANK_DEPOSIT~1~4~5678~2$"))
        assert.is_not_nil(strmatch(Mock.addon[2].text, "^RUN~ITEM_DEPOSIT_EXACT~Bot~[^~]+~GBANK_DEPOSIT~1~4~5678~2$"))
    end)

    it("returns false without sending when bridge is absent, coordinates are missing, or itemId <= 0", function()
        assert.is_false(NS.CB_BridgeDepositItem("Bot", "BANK_DEPOSIT", { itemId = 5678 }))
        assert.is_false(NS.CB_BridgeDepositItem("Bot", "BANK_DEPOSIT", { bag = 1, slot = 4, itemId = 0 }))
        NS.bridgeState = "absent"
        assert.is_false(NS.CB_BridgeDepositItem("Bot", "BANK_DEPOSIT", cell))
        assert.equals(0, #Mock.addon)
    end)

    it("decodes URL-encoded bot name and schedules reconcile on OK and generic ERR", function()
        local reconciled = {}
        local oldReconcile = NS.CB_ScheduleReconcile
        NS.CB_ScheduleReconcile = function(key, name)
            reconciled[#reconciled + 1] = { key = key, name = name }
        end

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "ITEM_DEPOSIT_EXACT~Bot%7E1~dep1~OK~OK~BANK_DEPOSIT~1~4~5678~2~2")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "ITEM_DEPOSIT_EXACT~Bot%7E1~dep2~ERR~FAILED~GBANK_DEPOSIT~1~4~5678~2~0")

        NS.CB_ScheduleReconcile = oldReconcile
        assert.same({
            { key = "bot~1", name = "Bot~1" },
            { key = "bot~1", name = "Bot~1" },
        }, reconciled)
    end)
end)

describe("Bridge stats (GET~STATS and STATS~ packet)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = {
            mirabella = { name = "Mirabella" }
        }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        Mock.party = 1
    end)

    it("dispatches GET~STATS~botName via bridge and marks in-flight without whispering", function()
        local entry = CleanBot_PartyBots.mirabella
        NS.CB_FetchStats(entry)
        assert.equals(1, #Mock.addon)
        assert.equals("GET~STATS~Mirabella", Mock.addon[1].text)
        assert.equals(0, #Mock.whispers)
        assert.is_true(entry.awaitingMoney)
        assert.equals(0, entry.moneyTimeout)

        -- In-flight dedup: second call bounces
        NS.CB_FetchStats(entry)
        assert.equals(1, #Mock.addon)
    end)

    it("parses incoming STATS~ wire payload and updates bot entry", function()
        local entry = CleanBot_PartyBots.mirabella
        entry.awaitingMoney = true
        entry.moneyTimeout = 5.0

        -- STATS~name~level~gold~silver~copper~bagUsed~bagTotal~durabilityPct~xpPct~manaPct
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATS~Mirabella~80~12~34~56~8~20~95~41~100")

        assert.is_false(entry.awaitingMoney)
        assert.equals(0, entry.moneyTimeout)
        assert.is_not_nil(entry.statsAt)
        assert.equals(80, entry.level)
        assert.same({ gold = 12, silver = 34, copper = 56 }, entry.money)
        assert.equals(8, entry.inventory.bagUsed)
        assert.equals(20, entry.inventory.bagTotal)
        assert.equals(95, entry.durability)
        assert.equals("41", entry.xpPercent)
        assert.equals(100, entry.manaPct)
    end)

    it("whispers stats when bridge is absent", function()
        NS.bridgeState = "absent"
        local entry = CleanBot_PartyBots.mirabella
        NS.CB_FetchStats(entry)
        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("stats", Mock.whispers[1].text)
        assert.equals("Mirabella", Mock.whispers[1].target)
    end)
end)

describe("Bridge formations (GET~FORMATIONS and RUN~FORMATION)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = {
            mirabella = { name = "Mirabella" },
            artemis = { name = "Artemis" },
        }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.formationsPending = false
        NS.formationsTimeout = 0
        NS.formationsToken = nil
        Mock.party = 1
    end)

    it("dispatches GET~FORMATIONS~GROUP~~token via bridge and marks bots awaitingFormation", function()
        NS.CB_FetchFormationsBridge()
        assert.equals(1, #Mock.addon)
        assert.is_not_nil(Mock.addon[1].text:match("^GET~FORMATIONS~GROUP~~%d+%-forms%-%d+$"))
        assert.is_true(NS.formationsPending)
        assert.is_true(CleanBot_PartyBots.mirabella.awaitingFormation)
        assert.is_true(CleanBot_PartyBots.artemis.awaitingFormation)
        assert.equals(0, #Mock.whispers)

        -- Deduplication: second call without force does not send duplicate packet
        NS.CB_FetchFormationsBridge()
        assert.equals(1, #Mock.addon)
    end)

    it("parses FORMATIONS_BEGIN, FORMATIONS_ITEM, and FORMATIONS_END wire packets", function()
        NS.CB_FetchFormationsBridge()
        local token = NS.formationsToken

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_BEGIN~" .. token .. "~2")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_ITEM~" .. token .. "~Mirabella~arrow")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_ITEM~" .. token .. "~Artemis~melee")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_END~" .. token .. "~2")

        assert.is_false(NS.formationsPending)
        assert.equals("arrow", CleanBot_PartyBots.mirabella.formation)
        assert.is_false(CleanBot_PartyBots.mirabella.awaitingFormation)
        assert.equals("melee", CleanBot_PartyBots.artemis.formation)
        assert.is_false(CleanBot_PartyBots.artemis.awaitingFormation)
    end)

    it("clears awaitingFormation flag when ITEM returns '?' without corrupting existing formation", function()
        CleanBot_PartyBots.mirabella.formation = "arrow"
        NS.CB_FetchFormationsBridge()
        local token = NS.formationsToken

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_ITEM~" .. token .. "~Mirabella~%3F")

        assert.is_false(CleanBot_PartyBots.mirabella.awaitingFormation)
        assert.equals("arrow", CleanBot_PartyBots.mirabella.formation)
    end)

    it("ignores FORMATIONS_ITEM and FORMATIONS_END with stale token", function()
        CleanBot_PartyBots.mirabella.formation = "arrow"
        NS.CB_FetchFormationsBridge()
        local oldToken = NS.formationsToken

        NS.CB_FetchFormationsBridge(true)
        local newToken = NS.formationsToken
        assert.is_true(oldToken ~= newToken)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_ITEM~" .. oldToken .. "~Mirabella~melee")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_END~" .. oldToken .. "~1")

        assert.is_true(NS.formationsPending)
        assert.equals(newToken, NS.formationsToken)
        assert.equals("arrow", CleanBot_PartyBots.mirabella.formation)
        assert.is_true(CleanBot_PartyBots.mirabella.awaitingFormation)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_ITEM~" .. newToken .. "~Mirabella~shield")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATIONS_END~" .. newToken .. "~1")

        assert.is_false(NS.formationsPending)
        assert.is_nil(NS.formationsToken)
        assert.equals("shield", CleanBot_PartyBots.mirabella.formation)
        assert.is_false(CleanBot_PartyBots.mirabella.awaitingFormation)
    end)

    it("dispatches RUN~FORMATION~GROUP~~token~formation for allowed formations in group command", function()
        if not NS.CB_SendGroupCommand then dofile("CommandControls.lua") end
        NS.CB_SendGroupCommand("formation far")

        assert.equals(1, #Mock.addon)
        assert.is_not_nil(Mock.addon[1].text:match("^RUN~FORMATION~GROUP~~%d+%-setform%-%d+~far$"))
        assert.equals("far", CleanBot_PartyBots.mirabella.formation)
        assert.equals("far", CleanBot_PartyBots.artemis.formation)
        assert.equals(0, #Mock.chat)
    end)

    it("whispers formation ? when bridge is absent", function()
        NS.bridgeState = "absent"
        local entry = CleanBot_PartyBots.mirabella
        NS.CB_FetchFormation(entry)

        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("formation ?", Mock.whispers[1].text)
        assert.equals("Mirabella", Mock.whispers[1].target)
        assert.is_true(entry.awaitingFormation)
    end)

    it("handles FORMATION_ACK and triggers re-fetch on failure", function()
        local reFetchCalled = false
        local oldFetch = NS.CB_FetchFormationsBridge
        NS.CB_FetchFormationsBridge = function(force)
            if force then reFetchCalled = true end
        end

        -- ACK with succeeded = 2, failed = 0
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATION_ACK~GROUP~~tok123~2~0~shield")
        assert.equals("shield", CleanBot_PartyBots.mirabella.formation)
        assert.equals("shield", CleanBot_PartyBots.artemis.formation)
        assert.is_false(reFetchCalled)

        -- ACK with failed = 1 triggers reconciliation
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "FORMATION_ACK~GROUP~~tok123~1~1~shield")
        assert.is_true(reFetchCalled)

        NS.CB_FetchFormationsBridge = oldFetch
    end)
end)

describe("Spellbook bridge gating and timeout", function()
    local NS = CleanBotNS

    before_each(function()
        Mock.reset()
        Mock.party = 1
        NS.bridgeState = "present"
        CleanBot_PartyBots = {
            mirabella = {
                name      = "Mirabella",
                class     = "MAGE",
                combat    = {},
                nonCombat = {},
                classData = {},
            },
        }
    end)

    it("does not send GET~SPELLBOOK or set awaitingSpellbook when bridge is absent", function()
        NS.bridgeState = "absent"
        NS.CB_RequestSpellbook("mirabella", "Mirabella", false)

        assert.equals(0, #Mock.addon)
        assert.is_nil(CleanBot_PartyBots.mirabella.awaitingSpellbook)
    end)

    it("sends GET~SPELLBOOK and sets awaitingSpellbook when bridge is present", function()
        NS.bridgeState = "present"
        NS.CB_RequestSpellbook("mirabella", "Mirabella", false)

        assert.equals(1, #Mock.addon)
        assert.equals("MBOT", Mock.addon[1].prefix)
        assert.is_true(Mock.addon[1].text:find("^GET~SPELLBOOK~Mirabella~") ~= nil)
        assert.is_true(CleanBot_PartyBots.mirabella.awaitingSpellbook)
    end)

    it("times out awaitingSpellbook after QUERY_TIMEOUT in invTickFrame", function()
        NS.bridgeState = "present"
        NS.CB_RequestSpellbook("mirabella", "Mirabella", false)
        assert.is_true(CleanBot_PartyBots.mirabella.awaitingSpellbook)

        -- Advance time past QUERY_TIMEOUT (10.0s)
        Mock.tick(10.1)

        assert.is_false(CleanBot_PartyBots.mirabella.awaitingSpellbook)
        assert.equals(0, CleanBot_PartyBots.mirabella.spellbookTimeout)
    end)

    it("skips duplicate GET~SPELLBOOK while awaitingSpellbook is in flight", function()
        NS.bridgeState = "present"
        NS.CB_RequestSpellbook("mirabella", "Mirabella", false)
        NS.CB_RequestSpellbook("mirabella", "Mirabella", false)
        NS.CB_RequestSpellbook("mirabella", "Mirabella", true)

        assert.equals(1, #Mock.addon)
    end)

    it("allows forced GET~SPELLBOOK refresh once cached and not in flight", function()
        NS.bridgeState = "present"
        CleanBot_PartyBots.mirabella.spells = { { id = 100, name = "Frostbolt" } }
        NS.CB_RequestSpellbook("mirabella", "Mirabella", false)
        assert.equals(0, #Mock.addon)

        NS.CB_RequestSpellbook("mirabella", "Mirabella", true)
        assert.equals(1, #Mock.addon)
    end)

    local function withSpellApi(fn)
        local origInfo, origPassive, origLink = _G.GetSpellInfo, _G.IsPassiveSpell, _G.GetSpellLink
        local db = {
            [100] = { name = "Frostbolt",       rank = "Rank 1", icon = "icon100", passive = false },
            [150] = { name = "Arcane Blast",    rank = "Rank 1", icon = "icon150", passive = false },
            [200] = { name = "Arcane Mastery",  rank = "",       icon = "icon200", passive = true  },
        }
        _G.GetSpellInfo   = function(id) local s = db[id]; if s then return s.name, s.rank, s.icon end end
        _G.IsPassiveSpell = function(id) local s = db[id]; return s and s.passive or false end
        _G.GetSpellLink   = function(id) return "|Hspell:" .. id .. "|h[" .. (db[id] and db[id].name or id) .. "]|h" end
        local ok, err = pcall(fn)
        _G.GetSpellInfo, _G.IsPassiveSpell, _G.GetSpellLink = origInfo, origPassive, origLink
        if not ok then error(err) end
    end

    it("collects, deduplicates, and sorts spells from SB_BEGIN / SB_ITEM / SB_END", function()
        withSpellApi(function()
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_BEGIN~Mirabella~sb1")
            assert.is_true(CleanBot_PartyBots.mirabella.awaitingSpellbook)

            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_ITEM~Mirabella~sb1~200,100,100")
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_ITEM~Mirabella~sb1~150")
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_END~Mirabella~sb1")

            local entry = CleanBot_PartyBots.mirabella
            assert.is_false(entry.awaitingSpellbook)
            assert.is_nil(entry.spellbookStaging)
            assert.is_nil(entry.spellbookSeen)
            assert.equals(3, #entry.spells)
            assert.equals("Arcane Blast", entry.spells[1].name)
            assert.equals("Frostbolt", entry.spells[2].name)
            assert.equals("Arcane Mastery", entry.spells[3].name)
            assert.is_true(entry.spells[3].isPassive)
        end)
    end)

    it("creates a default bot entry when SB_BEGIN arrives for an unknown bot", function()
        withSpellApi(function()
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_BEGIN~Newbot~sb2")
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_ITEM~Newbot~sb2~100")
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SB_END~Newbot~sb2")

            local entry = CleanBot_PartyBots.newbot
            assert.is_not_nil(entry)
            assert.equals("Newbot", entry.name)
            assert.equals("WARRIOR", entry.class)
            assert.is_not_nil(entry.combat)
            assert.is_not_nil(entry.nonCombat)
            assert.is_not_nil(entry.classData)
            assert.is_false(entry.awaitingSpellbook)
            assert.equals(1, #entry.spells)
            assert.equals(100, entry.spells[1].id)
        end)
    end)
end)

describe("Talent spec list bridge routing and handling", function()
    local NS = CleanBotNS

    before_each(function()
        Mock.reset()
        Mock.party = 1
        CleanBot_PartyBots = {
            artemis = {
                name  = "Artemis",
                class = "WARRIOR",
            },
        }
        NS.premadeSpecs = {}
        NS.premadeSpecsFetching = {}
        NS.pendingSpecListRequests = {}
    end)

    it("sends GET~TALENT_SPEC_LIST with unique token when bridge is present", function()
        NS.bridgeState = "present"
        NS.CB_FetchSpecList("artemis", CleanBot_PartyBots.artemis)

        assert.equals(1, #Mock.addon)
        assert.equals(0, #Mock.whispers)
        assert.equals("MBOT", Mock.addon[1].prefix)
        assert.is_true(Mock.addon[1].text:find("^GET~TALENT_SPEC_LIST~Artemis~") ~= nil)
        assert.is_true(NS.premadeSpecsFetching["WARRIOR"])
    end)

    it("falls back to whisper 'talents spec list' when bridge is absent", function()
        NS.bridgeState = "absent"
        NS.CB_FetchSpecList("artemis", CleanBot_PartyBots.artemis)

        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("talents spec list", Mock.whispers[1].text)
        assert.equals("Artemis", Mock.whispers[1].target)
        assert.is_true(NS.premadeSpecsFetching["WARRIOR"])
    end)

    it("parses incoming spec items and populates premadeSpecs on END", function()
        NS.bridgeState = "present"
        NS.CB_FetchSpecList("artemis", CleanBot_PartyBots.artemis)

        local sentMsg = Mock.addon[1].text
        local token = sentMsg:match("^GET~TALENT_SPEC_LIST~Artemis~(.+)$")
        assert.is_not_nil(token)

        local syncCalled = false
        local oldSync = NS.CB_SyncTalentSpec
        NS.CB_SyncTalentSpec = function(key)
            if key == "artemis" then syncCalled = true end
        end

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_BEGIN~Artemis~" .. token)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_CURRENT~Artemis~" .. token .. "~0~51~0~20")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_ITEM~Artemis~" .. token .. "~1~arms%20pve~51-0-20")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_ITEM~Artemis~" .. token .. "~2~fury%20pve~18-53-0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_END~Artemis~" .. token)

        assert.is_true(syncCalled)
        assert.is_nil(NS.premadeSpecsFetching["WARRIOR"])
        assert.is_not_nil(NS.premadeSpecs["WARRIOR"])
        assert.equals(2, #NS.premadeSpecs["WARRIOR"])
        assert.equals("arms pve", NS.premadeSpecs["WARRIOR"][1].name)
        assert.are.same({ 51, 0, 20 }, NS.premadeSpecs["WARRIOR"][1].t)
        assert.equals("fury pve", NS.premadeSpecs["WARRIOR"][2].name)
        assert.are.same({ 18, 53, 0 }, NS.premadeSpecs["WARRIOR"][2].t)

        NS.CB_SyncTalentSpec = oldSync
    end)

    it("isolates parallel requests by token avoiding cross-contamination", function()
        CleanBot_PartyBots.mirabella = { name = "Mirabella", class = "MAGE" }
        NS.bridgeState = "present"

        NS.CB_FetchSpecList("artemis", CleanBot_PartyBots.artemis)
        local tok1 = Mock.addon[1].text:match("^GET~TALENT_SPEC_LIST~Artemis~(.+)$")

        NS.CB_FetchSpecList("mirabella", CleanBot_PartyBots.mirabella)
        local tok2 = Mock.addon[2].text:match("^GET~TALENT_SPEC_LIST~Mirabella~(.+)$")

        assert.is_true(tok1 ~= tok2)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_BEGIN~Mirabella~" .. tok2)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_ITEM~Mirabella~" .. tok2 .. "~1~frost%20pve~0-0-71")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "TALENT_SPEC_END~Mirabella~" .. tok2)

        assert.is_not_nil(NS.premadeSpecs["MAGE"])
        assert.equals(1, #NS.premadeSpecs["MAGE"])
        assert.equals("frost pve", NS.premadeSpecs["MAGE"][1].name)
        assert.is_nil(NS.premadeSpecs["WARRIOR"])
    end)
end)

describe("Bridge professions and recipes protocol", function()
    local NS

    before_each(function()
        Mock.reset()
        NS = CleanBotNS
        CleanBot_PartyBots = {
            artemis = {
                name = "Artemis",
                class = "WARRIOR",
                level = 80,
            },
        }
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "HELLO_ACK~2")
        Mock.party = 1
        Mock.addon = {}
    end)

    it("sends GET~PROFESSION query and respects TTL", function()
        NS.CB_FetchProfessions("artemis", "Artemis")
        assert.equals(1, #Mock.addon)
        assert.equals("GET~PROFESSION~Artemis", Mock.addon[1].text)

        -- Immediate second call without force does not duplicate
        NS.CB_FetchProfessions("artemis", "Artemis")
        assert.equals(1, #Mock.addon)

        -- Force flag bypasses TTL
        NS.CB_FetchProfessions("artemis", "Artemis", true)
        assert.equals(2, #Mock.addon)
        assert.equals("GET~PROFESSION~Artemis", Mock.addon[2].text)
    end)

    it("parses PROFESSION~ packet into entry.professions", function()
        local payload = "PROFESSION~Artemis~engineering:150/225;mining:225/300;cooking:75/150"
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", payload)

        local entry = CleanBot_PartyBots.artemis
        assert.is_not_nil(entry.professions)
        assert.equals(3, #entry.professions)

        assert.equals("engineering", entry.professions[1].key)
        assert.equals("Engineering", entry.professions[1].name)
        assert.equals(150, entry.professions[1].cur)
        assert.equals(225, entry.professions[1].max)
        assert.equals(202, entry.professions[1].skillId)

        assert.equals("mining", entry.professions[2].key)
        assert.equals("Mining", entry.professions[2].name)
        assert.equals(225, entry.professions[2].cur)
        assert.equals(300, entry.professions[2].max)
        assert.equals(186, entry.professions[2].skillId)

        assert.equals("cooking", entry.professions[3].key)
        assert.equals("Cooking", entry.professions[3].name)
        assert.equals(75, entry.professions[3].cur)
        assert.equals(150, entry.professions[3].max)
        assert.equals(185, entry.professions[3].skillId)
    end)

    it("streams and collects PROFESSION_RECIPES packets", function()
        NS.CB_FetchProfessionRecipes("artemis", "Artemis", 202)
        assert.equals(1, #Mock.addon)
        local token = Mock.addon[1].text:match("^GET~PROFESSION_RECIPES~Artemis~202~(.+)$")
        assert.is_not_nil(token)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPES_BEGIN~Artemis~" .. token .. "~202")

        -- Item 1: Gun recipe (orange, craftable 2, 2 copper tubes and 4 bolts)
        local mats1 = "4359:2:5;4360:4:10"
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPES_ITEM~Artemis~" .. token .. "~202~3928~4362~orange~2~" .. mats1)

        -- Item 2: Bomb recipe (yellow, craftable 0)
        local mats2 = "4359:1:0"
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPES_ITEM~Artemis~" .. token .. "~202~3930~4364~yellow~0~" .. mats2)

        -- Item 3: Profession launcher ability / utility spell (Engineering 4036: itemId 0 and no reagents - should be filtered)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPES_ITEM~Artemis~" .. token .. "~202~4036~0~optimal~0~")

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPES_END~Artemis~" .. token .. "~202")

        local entry = CleanBot_PartyBots.artemis
        assert.is_not_nil(entry.professionRecipes)
        assert.is_not_nil(entry.professionRecipes[202])
        local list = entry.professionRecipes[202].recipes
        assert.equals(2, #list)

        assert.equals(3928, list[1].spellId)
        assert.equals(4362, list[1].itemId)
        assert.equals("orange", list[1].difficulty)
        assert.equals(2, list[1].numAvailable)
        assert.equals(2, #list[1].reagents)
        assert.equals(4359, list[1].reagents[1].itemId)
        assert.equals(2, list[1].reagents[1].count)
        assert.equals(5, list[1].reagents[1].available)

        assert.equals(3930, list[2].spellId)
        assert.equals("yellow", list[2].difficulty)
        assert.equals(0, list[2].numAvailable)
    end)

    it("prunes timed out recipe requests after QUERY_TIMEOUT", function()
        NS.CB_FetchProfessionRecipes("artemis", "Artemis", 202)
        local token = Mock.addon[1].text:match("^GET~PROFESSION_RECIPES~Artemis~202~(.+)$")
        assert.is_not_nil(NS.pendingRecipeRequests[token])

        -- Advance time by 11 seconds
        Mock.tick(11)

        assert.is_nil(NS.pendingRecipeRequests[token])
    end)

end)

describe("INV_END and INV_EXACT_END record inventoryAt timestamp", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = {
            artemis = { name = "Artemis", inventory = { items = {} } },
        }
    end)

    it("sets inventoryAt on INV_END", function()
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_END~Artemis")
        assert.is_not_nil(CleanBot_PartyBots.artemis.inventoryAt)
    end)

    it("sets inventoryAt on INV_EXACT_END", function()
        NS.pendingInvRequests = { t1 = { key = "artemis", items = {}, bagTotal = 0, bagUsed = 0, bagRecords = 0, expires = 9999, failed = false } }
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_BEGIN~Artemis~t1")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_TOTALS~Artemis~t1~12345~0~0")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "INV_EXACT_END~Artemis~t1")
        assert.is_not_nil(CleanBot_PartyBots.artemis.inventoryAt)
    end)
end)

describe("Bridge craft recipe (RUN~CRAFT_RECIPE and PROFESSION_RECIPE_CRAFT)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = {
            artemis = { name = "Artemis" },
        }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.craftPending = {}
        Mock.party = 1
    end)

    it("sends RUN~CRAFT_RECIPE with expected fields when bridge is present", function()
        local ok = NS.CB_BridgeCraftRecipe("artemis", "Artemis", 202, 3918, 4358)
        assert.is_true(ok)
        assert.equals(1, #Mock.addon)
        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE~Artemis~([^~]+)~202~3918~4358$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.craftPending[token])
        assert.equals(202, NS.craftPending[token].skillId)
        assert.equals(3918, NS.craftPending[token].spellId)
        assert.equals(4358, NS.craftPending[token].itemId)
    end)

    it("handles PROFESSION_RECIPE_CRAFT OK response and invokes callback", function()
        local cbCalled, cbSuccess, cbReason, cbItemId = false, nil, nil, nil
        NS.CB_BridgeCraftRecipe("artemis", "Artemis", 202, 3918, 4358, function(success, reason, itId)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
            cbItemId = itId
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE~Artemis~([^~]+)~202~3918~4358$")
        assert.is_not_nil(token)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPE_CRAFT~Artemis~" .. token .. "~202~3918~4358~OK~OK")

        assert.is_true(cbCalled)
        assert.is_true(cbSuccess)
        assert.equals("OK", cbReason)
        assert.equals(4358, cbItemId)
        assert.is_nil(NS.craftPending[token])
    end)

    it("handles PROFESSION_RECIPE_CRAFT ERR response and cleans pending token", function()
        local cbCalled, cbSuccess, cbReason = false, nil, nil
        NS.CB_BridgeCraftRecipe("artemis", "Artemis", 202, 3918, 4358, function(success, reason)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE~Artemis~([^~]+)~202~3918~4358$")
        assert.is_not_nil(token)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "PROFESSION_RECIPE_CRAFT~Artemis~" .. token .. "~202~3918~4358~ERR~NO_MATERIALS")

        assert.is_true(cbCalled)
        assert.is_false(cbSuccess)
        assert.equals("NO_MATERIALS", cbReason)
        assert.is_nil(NS.craftPending[token])
    end)

    it("returns false if bridge is absent", function()
        NS.bridgeState = "absent"
        local ok = NS.CB_BridgeCraftRecipe("artemis", "Artemis", 202, 3918, 4358)
        assert.is_false(ok)
        assert.equals(0, #Mock.addon)
    end)

    it("times out pending craft request after QUERY_TIMEOUT", function()
        local cbCalled, cbSuccess, cbReason = false, nil, nil
        NS.CB_BridgeCraftRecipe("artemis", "Artemis", 202, 3918, 4358, function(success, reason)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE~Artemis~([^~]+)~202~3918~4358$")
        assert.is_not_nil(NS.craftPending[token])

        -- Advance time past 10s
        Mock.tick(11)

        assert.is_nil(NS.craftPending[token])
        assert.is_true(cbCalled)
        assert.is_false(cbSuccess)
        assert.equals("TIMEOUT", cbReason)
    end)
end)

describe("Bridge craft recipe target (RUN~CRAFT_RECIPE_TARGET and CRAFT_RECIPE_TARGET_RESULT)", function()
    before_each(function()
        Mock.reset()
        CleanBot_PartyBots = {
            artemis = { name = "Artemis" },
        }
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        NS.craftTargetPending = {}
        Mock.party = 1
    end)

    it("sends RUN~CRAFT_RECIPE_TARGET with expected fields when bridge is present", function()
        local ok = NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 255, 8, 43210)
        assert.is_true(ok)
        assert.equals(1, #Mock.addon)
        assert.equals("MBOT", Mock.addon[1].prefix)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~255~8~43210$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.craftTargetPending[token])
        assert.equals(333, NS.craftTargetPending[token].skillId)
        assert.equals(27960, NS.craftTargetPending[token].spellId)
        assert.equals(255, NS.craftTargetPending[token].targetBag)
        assert.equals(8, NS.craftTargetPending[token].targetSlot)
        assert.equals(43210, NS.craftTargetPending[token].targetItemId)
    end)

    it("accepts slot 0 for head equipment slot", function()
        local ok = NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 255, 0, 43210)
        assert.is_true(ok)
        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~255~0~43210$")
        assert.is_not_nil(token)
        assert.equals(0, NS.craftTargetPending[token].targetSlot)
    end)

    it("handles CRAFT_RECIPE_TARGET_RESULT OK response and invokes callback", function()
        local cbCalled, cbSuccess, cbReason, cbItem = false, nil, nil, nil
        NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 255, 8, 43210, function(success, reason, targetItemId)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
            cbItem = targetItemId
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~255~8~43210$")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "CRAFT_RECIPE_TARGET_RESULT~" .. token .. "~Artemis~OK~OK~333~27960~255~8~43210")

        assert.is_true(cbCalled)
        assert.is_true(cbSuccess)
        assert.equals("OK", cbReason)
        assert.equals(43210, cbItem)
        assert.is_nil(NS.craftTargetPending[token])
    end)

    it("handles CRAFT_RECIPE_TARGET_RESULT ERR response and cleans pending token", function()
        local cbCalled, cbSuccess, cbReason = false, nil, nil
        NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 255, 8, 43210, function(success, reason)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~255~8~43210$")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "CRAFT_RECIPE_TARGET_RESULT~" .. token .. "~Artemis~ERR~INVALID_TARGET_ITEM~333~27960~255~8~43210")

        assert.is_true(cbCalled)
        assert.is_false(cbSuccess)
        assert.equals("INVALID_TARGET_ITEM", cbReason)
        assert.is_nil(NS.craftTargetPending[token])
    end)

    it("returns false if bridge is absent", function()
        NS.bridgeState = "absent"
        local ok = NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 255, 8, 43210)
        assert.is_false(ok)
        assert.equals(0, #Mock.addon)
    end)

    it("times out pending craft target request after QUERY_TIMEOUT", function()
        local cbCalled, cbSuccess, cbReason = false, nil, nil
        NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 255, 8, 43210, function(success, reason)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~255~8~43210$")
        assert.is_not_nil(NS.craftTargetPending[token])

        Mock.tick(11)

        assert.is_nil(NS.craftTargetPending[token])
        assert.is_true(cbCalled)
        assert.is_false(cbSuccess)
        assert.equals("TIMEOUT", cbReason)
    end)

    it("sends RUN~CRAFT_RECIPE_TARGET with bag 0 (backpack) for item or vellum target", function()
        local ok = NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 0, 3, 37602)
        assert.is_true(ok)
        assert.equals(1, #Mock.addon)
        assert.equals("MBOT", Mock.addon[1].prefix)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~0~3~37602$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.craftTargetPending[token])
        assert.equals(333, NS.craftTargetPending[token].skillId)
        assert.equals(27960, NS.craftTargetPending[token].spellId)
        assert.equals(0, NS.craftTargetPending[token].targetBag)
        assert.equals(3, NS.craftTargetPending[token].targetSlot)
        assert.equals(37602, NS.craftTargetPending[token].targetItemId)
    end)

    it("sends RUN~CRAFT_RECIPE_TARGET with bag 1-4 for inventory bag item", function()
        local ok = NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 2, 5, 43145)
        assert.is_true(ok)
        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~2~5~43145$")
        assert.is_not_nil(token)
        assert.equals(2, NS.craftTargetPending[token].targetBag)
        assert.equals(5, NS.craftTargetPending[token].targetSlot)
        assert.equals(43145, NS.craftTargetPending[token].targetItemId)
    end)

    it("handles CRAFT_RECIPE_TARGET_RESULT OK for bag items", function()
        local cbCalled, cbSuccess, cbReason, cbItem = false, nil, nil, nil
        NS.CB_BridgeCraftRecipeTarget("artemis", "Artemis", 333, 27960, 1, 4, 37603, function(success, reason, targetItemId)
            cbCalled = true
            cbSuccess = success
            cbReason = reason
            cbItem = targetItemId
        end)

        local token = Mock.addon[1].text:match("^RUN~CRAFT_RECIPE_TARGET~([^~]+)~Artemis~333~27960~1~4~37603$")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "CRAFT_RECIPE_TARGET_RESULT~" .. token .. "~Artemis~OK~OK~333~27960~1~4~37603")

        assert.is_true(cbCalled)
        assert.is_true(cbSuccess)
        assert.equals("OK", cbReason)
        assert.equals(37603, cbItem)
        assert.is_nil(NS.craftTargetPending[token])
    end)
end)

describe("Centralized token generation (CB_NextToken)", function()
    local NS = CleanBotNS

    it("generates tokens conforming to bridge protocol requirements", function()
        local tok1 = NS.CB_NextToken("test")
        assert.is_not_nil(tok1)
        assert.is_not_nil(tok1:match("^%d+%-test%-%d+$"))
        assert.is_true(#tok1 <= 64)
        assert.is_not_nil(tok1:match("^[a-zA-Z0-9_.:%-]+$"))
    end)

    it("uses default 'tok' prefix when prefix is omitted", function()
        local tok = NS.CB_NextToken()
        assert.is_not_nil(tok:match("^%d+%-tok%-%d+$"))
    end)

    it("increments sequence numbers monotonically", function()
        local tok1 = NS.CB_NextToken("seq")
        local tok2 = NS.CB_NextToken("seq")
        local s1 = tonumber(tok1:match("%-(%d+)$"))
        local s2 = tonumber(tok2:match("%-(%d+)$"))
        assert.is_not_nil(s1)
        assert.is_not_nil(s2)
        assert.is_true(s2 > s1)
    end)

    it("uses standardized sb prefix for spellbook tokens", function()
        Mock.reset()
        Mock.party = 1
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        NS.CB_RequestSpellbook("bot", "Bot", false)
        assert.equals(1, #Mock.addon)
        assert.is_not_nil(Mock.addon[1].text:match("^GET~SPELLBOOK~Bot~%d+%-sb%-%d+$"))
    end)

    it("purges stale bulkSellPending entries after timeout", function()
        Mock.reset()
        Mock.party = 1
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        NS.CB_BridgeBulkSell("bot", "Bot")

        local token = Mock.addon[1].text:match("^RUN~ITEM_ACTION~Bot~([^~]+)~SELL_GREY~0~0~V2$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.bulkSellPending[token])

        Mock.tick(10.1)
        assert.is_nil(NS.bulkSellPending[token])
    end)

    it("purges stale withdrawPending entries after timeout", function()
        Mock.reset()
        Mock.party = 1
        CleanBot_PartyBots = { bot = { name = "Bot" } }
        NS.bridgeState = "present"
        local sent = NS.CB_BridgeWithdrawItem("bot", "Bot", "|Hitem:12345|h[Item]|h", 1)
        assert.is_true(sent)

        local token = Mock.addon[1].text:match("^RUN~ITEM_ACTION~Bot~([^~]+)~BANK_WITHDRAW~12345~1$")
        assert.is_not_nil(token)
        assert.is_not_nil(NS.withdrawPending[token])

        Mock.tick(10.1)
        assert.is_nil(NS.withdrawPending[token])
    end)
end)

describe("Bridge detection lifecycle", function()
    local nsNames = { "CB_SendBotCommand", "CB_RefreshSelfBotCheckbox", "CleanBot_RefreshTabs",
        "selfBotActive", "bridgeState", "bridgeReady", "bridgeDetecting", "loginPhaseActive", "debugBridgeOverride",
        "probed", "awaitingProbe", "joinCandidates" }
    local globalNames = { "UnitClass", "CleanBotFrame", "CleanBot_PartyBots", "CleanBot_SavedVars" }
    local savedNS, savedGlobals = {}, {}
    for _, name in ipairs(nsNames) do savedNS[name] = NS[name] end
    for _, name in ipairs(globalNames) do savedGlobals[name] = _G[name] end

    before_each(function()
        Mock.reset()
        NS.selfBotActive = false
        NS.bridgeState = "unknown"
        NS.bridgeReady = false
        NS.bridgeDetecting = false
        NS.loginPhaseActive = false
        NS.debugBridgeOverride = nil
        NS.probed, NS.awaitingProbe, NS.joinCandidates = {}, {}, {}
        NS.CB_SendBotCommand = function() end
        NS.CB_RefreshSelfBotCheckbox = nil
        NS.CleanBot_RefreshTabs = function() end
        CleanBot_PartyBots = {}
        CleanBot_SavedVars = {}
        _G.UnitClass = function() return "Warrior", "WARRIOR" end
        _G.CleanBotFrame = CreateFrame("Frame")
    end)

    it("detects the bridge on world entry while solo with SelfBot inactive", function()
        Mock.fireEvent("PLAYER_ENTERING_WORLD")
        assert.equals("HELLO~1", Mock.addon[1].text)
        assert.equals("WHISPER", Mock.addon[1].channel)
        assert.equals(UnitName("player"), Mock.addon[1].target)
        assert.is_false(NS.selfBotActive)
        assert.equals(0, #Mock.chat)
    end)

    for _, scenario in ipairs({
        { name = "starts detection once while unresolved", state = "unknown", detecting = false, hello = 1 },
        { name = "does not duplicate pending detection", state = "unknown", detecting = true, hello = 0 },
        { name = "does not restart a present bridge", state = "present", detecting = false, hello = 0 },
        { name = "does not restart an absent bridge", state = "absent", detecting = false, hello = 0 },
    }) do
        it(scenario.name, function()
            NS.bridgeState = scenario.state
            NS.bridgeDetecting = scenario.detecting
            NS.CB_SetSelfBotActive(true)
            NS.CB_SetSelfBotActive(true)
            local hello = 0
            for _, packet in ipairs(Mock.addon) do
                if packet.text == "HELLO~1" then hello = hello + 1 end
            end
            assert.equals(scenario.hello, hello)
            if scenario.hello > 0 then
                assert.equals(UnitName("player"), Mock.addon[1].target)
            end
            assert.equals(scenario.state, NS.bridgeState)
            assert.is_true(NS.selfBotActive)
        end)
    end

    for _, name in ipairs(nsNames) do NS[name] = savedNS[name] end
    for _, name in ipairs(globalNames) do _G[name] = savedGlobals[name] end
end)

local selfBotOriginalRefreshTabs = NS.CleanBot_RefreshTabs
NS.CleanBot_RefreshTabs = function() end

describe("CHAT_MSG_SYSTEM self-bot state tracking", function()
    before_each(function()
        Mock.reset()
        NS.selfBotActive = false
        CleanBot_SavedVars = {}
        _G.UnitClass = _G.UnitClass or function() return "Warrior", "WARRIOR" end
        _G.CleanBotFrame = _G.CleanBotFrame or CreateFrame("Frame", "CleanBotFrame")
    end)

    it("records activation from 'SelfBot is now active.'", function()
        Mock.fireEvent("CHAT_MSG_SYSTEM", "SelfBot is now active.")
        assert.is_true(NS.selfBotActive)
    end)

    it("records deactivation from 'SelfBot is now deactivated.'", function()
        NS.selfBotActive = true
        Mock.fireEvent("CHAT_MSG_SYSTEM", "SelfBot is now deactivated.")
        assert.is_false(NS.selfBotActive)
    end)

end)

describe("SelfBot bridge routing", function()
    before_each(function()
        Mock.reset()
        NS.bridgeState = "present"
        NS.bridgeReady = true
        NS.bridgeDetecting = false
        NS.debugBridgeOverride = nil
        CleanBot_PartyBots = {}
        CleanBot_SavedVars = {}
        _G.UnitClass = function() return "Warrior", "WARRIOR" end
        _G.CleanBotFrame = CreateFrame("Frame", "CleanBotFrame")
        Mock.fireEvent("CHAT_MSG_SYSTEM", "SelfBot is now deactivated.")
    end)

    local function reply(opcode, token, status, active, reason)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", opcode .. "~" .. token .. "~" .. status .. "~" .. active .. "~" .. reason)
    end

    it("reads the real state while solo with SelfBot off", function()
        local token = NS.CB_RequestSelfBotState()
        assert.equals("GET~SELF_BOT~" .. token, Mock.addon[1].text)
        assert.equals("WHISPER", Mock.addon[1].channel)
        reply("SELF_BOT_STATE", token, "OK", "1", "STATE")
        assert.is_true(NS.selfBotActive)
        assert.is_not_nil(CleanBot_PartyBots.testplayer)
        assert.equals(0, #Mock.chat)
        assert.is_nil(CleanBot_SavedVars.selfBotActive)
    end)

    it("queries SelfBot state after the bridge is discovered", function()
        Mock.fireEvent("PLAYER_ENTERING_WORLD")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "HELLO_ACK~1")
        local found = false
        for _, packet in ipairs(Mock.addon) do
            if packet.text:match("^GET~SELF_BOT~") then found = true end
            assert.is_nil(packet.text:match("^RUN~SELF_BOT~"))
        end
        assert.is_true(found)
    end)

    it("accepts APPLIED and ALREADY responses for both requested states", function()
        local cases = {
            { enabled = true, active = "1", reason = "APPLIED" },
            { enabled = true, active = "1", reason = "ALREADY_ENABLED" },
            { enabled = false, active = "0", reason = "APPLIED" },
            { enabled = false, active = "0", reason = "ALREADY_DISABLED" },
        }
        for _, case in ipairs(cases) do
            local token = NS.CB_SetSelfBotEnabled(case.enabled)
            reply("SELF_BOT_RESULT", token, "OK", case.active, case.reason)
            assert.equals(case.enabled, NS.selfBotActive)
        end
        assert.equals(0, #Mock.chat)
    end)

    it("uses the state returned with a bridge error without sending chat", function()
        local token = NS.CB_SetSelfBotEnabled(false)
        reply("SELF_BOT_RESULT", token, "ERR", "1", "RATE_LIMIT")
        assert.is_true(NS.selfBotActive)
        assert.equals(0, #Mock.chat)
    end)

    it("ignores stale tokens, wrong response types, and invalid fields", function()
        local old = NS.CB_RequestSelfBotState()
        reply("SELF_BOT_RESULT", old, "OK", "1", "APPLIED")
        assert.is_false(NS.selfBotActive)
        local current = NS.CB_SetSelfBotEnabled(true)
        reply("SELF_BOT_STATE", old, "OK", "1", "STATE")
        reply("SELF_BOT_STATE", current, "OK", "1", "STATE")
        reply("SELF_BOT_RESULT", current, "OK", "invalid", "APPLIED")
        reply("SELF_BOT_RESULT", current, "invalid", "1", "APPLIED")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "SELF_BOT_RESULT~" .. current .. "~OK~1")
        reply("SELF_BOT_RESULT", current, "OK", "1", "APPLIED~extra")
        assert.is_false(NS.selfBotActive)
        reply("SELF_BOT_RESULT", current, "OK", "1", "APPLIED")
        assert.is_true(NS.selfBotActive)
    end)

    it("does not block repeated bridge commands or apply older responses", function()
        local first = NS.CB_SetSelfBotEnabled(true)
        local second = NS.CB_SetSelfBotEnabled(false)
        assert.equals(2, #Mock.addon)
        reply("SELF_BOT_RESULT", first, "OK", "1", "APPLIED")
        assert.is_false(NS.selfBotActive)
        reply("SELF_BOT_RESULT", second, "OK", "0", "APPLIED")
        assert.is_false(NS.selfBotActive)
    end)

    it("does not overwrite a manual chat confirmation with an older bridge read", function()
        local token = NS.CB_RequestSelfBotState()
        Mock.fireEvent("CHAT_MSG_SYSTEM", "SelfBot is now active.")
        reply("SELF_BOT_STATE", token, "OK", "0", "STATE")
        assert.is_true(NS.selfBotActive)
    end)

    it("keeps the pending bridge request when system text is not a SelfBot confirmation", function()
        local token = NS.CB_RequestSelfBotState()
        for _, message in ipairs({
            "Notice: SelfBot is now active.",
            "SelfBot is now active. Extra text.",
            "SelfBot is now inactive.",
            "SelfBot is now unavailable.",
        }) do
            Mock.fireEvent("CHAT_MSG_SYSTEM", message)
            assert.is_false(NS.selfBotActive)
        end
        reply("SELF_BOT_STATE", token, "OK", "1", "STATE")
        assert.is_true(NS.selfBotActive)
    end)

    it("does not fall back to chat on bridge timeout or late responses", function()
        local token = NS.CB_SetSelfBotEnabled(true)
        Mock.tick(5.1)
        assert.equals(0, #Mock.chat)
        assert.is_false(NS.selfBotActive)
        reply("SELF_BOT_RESULT", token, "OK", "1", "APPLIED")
        assert.is_false(NS.selfBotActive)
    end)

    it("sends chat immediately when the bridge has not been detected", function()
        NS.bridgeState = "unknown"
        NS.bridgeReady = false
        NS.CB_SetSelfBotEnabled(true)
        NS.CB_SetSelfBotEnabled(false)
        assert.equals(2, #Mock.chat)
        assert.equals(".playerbots bot self", Mock.chat[1].text)
        assert.equals(".playerbots bot self", Mock.chat[2].text)
        assert.equals(0, #Mock.addon)
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "HELLO_ACK~1")
        for _, packet in ipairs(Mock.addon) do
            assert.is_nil(packet.text:match("^RUN~SELF_BOT~"))
        end
    end)

    it("does not resend the chat toggle when bridge detection times out", function()
        NS.bridgeState = "unknown"
        NS.bridgeReady = false
        NS.CB_StartBridgeDetection()
        NS.CB_SetSelfBotEnabled(false)
        assert.equals(1, #Mock.chat)
        Mock.tick(3.1)
        assert.equals("absent", NS.bridgeState)
        assert.equals(1, #Mock.chat)
        assert.equals(".playerbots bot self", Mock.chat[1].text)
    end)

    it("requests SelfBot strategy state via bridge and queries formation and loot without co/nc chat", function()
        NS.bridgeState = "present"
        NS.bridgeReady = true
        local beforeAddonCount = #Mock.addon
        NS.CB_SetSelfBotActive(true)
        local sentStratToken = nil
        for i = beforeAddonCount + 1, #Mock.addon do
            sentStratToken = Mock.addon[i].text:match("^GET~SELF_STRATEGY_STATE~(%S+)$")
            if sentStratToken then break end
        end
        assert.is_not_nil(sentStratToken)

        -- Neither co ? nor nc ? should be whispered (they are handled silently via bridge)
        for _, whisper in ipairs(Mock.whispers) do
            assert.is_false(whisper.text == "co ?" or whisper.text == "nc ?")
        end

        -- Formation is queried directly since GET~FORMATIONS~GROUP excludes local player
        assert.equals(1, #Mock.whispers)
        assert.equals("formation ?", Mock.whispers[1].text)
        assert.equals("TestPlayer", Mock.whispers[1].target)

        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_BEGIN~" .. sentStratToken .. "~TestPlayer~1~1")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_ITEM~" .. sentStratToken .. "~TestPlayer~C~1~potions")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_ITEM~" .. sentStratToken .. "~TestPlayer~N~1~food")
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "STATE_END~" .. sentStratToken .. "~TestPlayer~1~1")

        local entry = CleanBot_PartyBots.testplayer
        assert.is_not_nil(entry)
        assert.is_true(entry.combat.usePotions)
        assert.is_true(entry.nonCombat.useFood)

        -- Formation reply populates formation
        Mock.fireEvent("CHAT_MSG_WHISPER", "Formation: chaos", "TestPlayer")
        assert.equals("chaos", entry.formation)

        -- Silence tick advances queue to send loot strategy query (ll ?)
        Mock.tick(0.6)
        assert.equals(2, #Mock.whispers)
        assert.equals("ll ?", Mock.whispers[2].text)
        assert.equals("TestPlayer", Mock.whispers[2].target)

        Mock.fireEvent("CHAT_MSG_WHISPER", "Loot strategy: normal", "TestPlayer")
        assert.equals("normal", entry.lootStrategy)
    end)

    it("queries formation ? directly for SelfBot via CB_FetchFormation when bridge is present", function()
        NS.bridgeState = "present"
        NS.bridgeReady = true
        Mock.reset()
        CleanBot_PartyBots = {
            testplayer = { name = "TestPlayer" },
        }
        local entry = CleanBot_PartyBots.testplayer
        NS.CB_FetchFormation(entry)

        assert.equals(0, #Mock.addon)
        assert.equals(1, #Mock.whispers)
        assert.equals("formation ?", Mock.whispers[1].text)
        assert.equals("TestPlayer", Mock.whispers[1].target)
        assert.is_true(entry.awaitingFormation)
    end)

    it("falls back to whispering co ? for SelfBot when bridge is absent", function()
        NS.bridgeState = "absent"
        NS.CB_SetSelfBotActive(true)
        local foundCo = false
        for _, whisper in ipairs(Mock.whispers) do
            if whisper.text == "co ?" and whisper.target == "TestPlayer" then
                foundCo = true
                break
            end
        end
        assert.is_true(foundCo)
    end)
end)

NS.CleanBot_RefreshTabs = selfBotOriginalRefreshTabs

describe("DETAIL packet parsing", function()
    local originalGsub = _G.gsub
    before_each(function()
        Mock.reset()
        _G.gsub = string.gsub
        NS.bridgeState = "present"
        NS.debugBridgeOverride = nil
        CleanBot_PartyBots = {}
    end)

    it("updates identity and class while preserving cached bot data", function()
        local entry = { name = "Bot", class = "WARRIOR", formation = "follow" }
        CleanBot_PartyBots.bot = entry
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "DETAIL~Bot~1~0~Death Knight~80~1~0~200")
        assert.equals(entry, CleanBot_PartyBots.bot)
        assert.equals("DEATHKNIGHT", entry.class)
        assert.equals("follow", entry.formation)
    end)

    it("ignores missing identity fields and truncated class fields", function()
        local packets = {
            "DETAIL~Bot~1~0~WARRIOR",
            "DETAIL~Bot~~0~WARRIOR~80",
            "DETAIL~Bot~1~~WARRIOR~80",
            "DETAIL~Bot~1~0~~80",
            "DETAIL~~1~0~WARRIOR~80",
        }
        for _, packet in ipairs(packets) do
            Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", packet)
        end
        assert.is_nil(next(CleanBot_PartyBots))
        Mock.fireEvent("CHAT_MSG_ADDON", "MBOT", "DETAIL~Bot~1~0~WARRIOR~80")
        assert.equals("WARRIOR", CleanBot_PartyBots.bot.class)
    end)

    describe("CB_UrlEncode", function()
        it("leaves normal strings unchanged", function()
            assert.equals("Rio", NS.CB_UrlEncode("Rio"))
            assert.equals("+aoe,-focus", NS.CB_UrlEncode("+aoe,-focus"))
        end)

        it("escapes %, ~, and newlines", function()
            assert.equals("a%7Eb", NS.CB_UrlEncode("a~b"))
            assert.equals("100%25", NS.CB_UrlEncode("100%"))
            assert.equals("line%0Anext", NS.CB_UrlEncode("line\nnext"))
            assert.equals("cr%0Dnext", NS.CB_UrlEncode("cr\rnext"))
        end)

        it("handles nil and numbers gracefully", function()
            assert.equals("", NS.CB_UrlEncode(nil))
            assert.equals("123", NS.CB_UrlEncode(123))
        end)
    end)

    _G.gsub = originalGsub
end)
