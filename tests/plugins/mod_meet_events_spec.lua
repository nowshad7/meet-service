local fake = require "tests.plugins.fake_prosody"

describe("mod_meet_events", function()
    local world, main, breakout

    local options = {
        muc_component = "muc.meet.jitsi",
        breakout_component = "breakout.meet.jitsi",
        muc_mapper_domain_base = "meet.jitsi",
        api_prefix = "http://app.internal/meet/api",
        api_headers = { Authorization = "Bearer secret" },
        api_timeout = 10,
        include_speaker_stats = true,
        include_user_info = true,
    }

    local function load(overrides)
        local merged = {}
        for key, value in pairs(options) do merged[key] = value end
        for key, value in pairs(overrides or {}) do merged[key] = value end
        world = fake.new({ host = "events.meet.jitsi", options = merged })
        main = world.add_component("muc.meet.jitsi")
        breakout = world.add_component("breakout.meet.jitsi")
        world.load("mod_meet_events")
    end

    local function create_room(component, jid, meeting_id)
        local room = fake.room(jid)
        room._data.meetingId = meeting_id
        world.rooms[jid] = room
        component:fire("muc-room-created", { room = room })
        return room
    end

    local function join(component, room, resource, user)
        local occupant = { jid = room.jid .. "/" .. resource, get_presence = function() return fake.stanza() end }
        component:fire("muc-occupant-joined", { room = room, occupant = occupant, origin = fake.session(user) })
        return occupant
    end

    local function last_request()
        return world.requests[#world.requests]
    end

    before_each(function() load() end)

    it("posts room created with the room attributes and the bearer header", function()
        create_room(main, "room@muc.meet.jitsi", "m-1")

        local request = last_request()
        assert.equal("http://app.internal/meet/api/events/room/created", request.url)
        assert.equal("POST", request.options.method)
        assert.equal("Bearer secret", request.options.headers.Authorization)
        assert.equal("application/json", request.options.headers["Content-Type"])
        assert.same({
            event_name = "muc-room-created",
            created_at = request.options.body.created_at,
            is_breakout = false,
            room_jid = "room@muc.meet.jitsi",
            room_name = "room",
            meeting_id = "m-1",
        }, request.options.body)
    end)

    it("posts joined and left with the token user and the active count", function()
        local room = create_room(main, "room@muc.meet.jitsi", "m-1")
        local occupant = join(main, room, "a", { id = "u1", name = "Ana", email = "ana@example.org", moderator = true })

        local joined = last_request()
        assert.equal("http://app.internal/meet/api/events/occupant/joined", joined.url)
        assert.equal("muc-occupant-joined", joined.options.body.event_name)
        assert.equal(1, joined.options.body.active_occupants_count)
        assert.equal("u1", joined.options.body.occupant.id)
        assert.equal("Ana", joined.options.body.occupant.name)
        assert.is_true(joined.options.body.occupant.moderator)
        assert.equal(occupant.jid, joined.options.body.occupant.occupant_jid)

        room.speakerStats = { [occupant.jid] = { totalDominantSpeakerTime = 4200 } }
        main:fire("muc-occupant-left", { room = room, occupant = occupant })

        local left = last_request()
        assert.equal("http://app.internal/meet/api/events/occupant/left", left.url)
        assert.equal(0, left.options.body.active_occupants_count)
        assert.equal(4200, left.options.body.occupant.total_dominant_speaker_time)
        assert.is_number(left.options.body.occupant.left_at)
    end)

    it("posts every occupant when the room is destroyed", function()
        local room = create_room(main, "room@muc.meet.jitsi", "m-1")
        local a = join(main, room, "a", { id = "u1" })
        join(main, room, "b", { id = "u2" })
        main:fire("muc-occupant-left", { room = room, occupant = a })
        main:fire("muc-room-destroyed", { room = room })

        local request = last_request()
        assert.equal("http://app.internal/meet/api/events/room/destroyed", request.url)
        assert.equal(2, #request.options.body.all_occupants)
        assert.is_number(request.options.body.destroyed_at)
    end)

    describe("dominant speaker time", function()
        -- The same state machine as SpeakerStats in mod_speakerstats_component.lua shipped in
        -- ghcr.io/jitsi/prosody:stable-11146-2, which meet-prosody is built on. It reads the fake clock.
        local function new_speaker_stats()
            local stats = {
                totalDominantSpeakerTime = 0,
                _dominantSpeakerStart = 0,
                _isSilent = false,
                _isDominantSpeaker = false,
            }
            function stats:setDominantSpeaker(is_now_dominant, silence)
                local now = world.clock * 1000
                if not self._isDominantSpeaker and is_now_dominant and not silence then
                    self._dominantSpeakerStart = now
                elseif self._isDominantSpeaker then
                    if not is_now_dominant then
                        if not self._isSilent then
                            self.totalDominantSpeakerTime = self.totalDominantSpeakerTime
                                + math.floor(now - self._dominantSpeakerStart)
                            self._dominantSpeakerStart = 0
                        end
                    elseif self._isSilent and not silence then
                        self._dominantSpeakerStart = now
                    elseif not self._isSilent and silence then
                        self.totalDominantSpeakerTime = self.totalDominantSpeakerTime
                            + math.floor(now - self._dominantSpeakerStart)
                        self._dominantSpeakerStart = 0
                    end
                end
                self._isDominantSpeaker = is_now_dominant
                self._isSilent = silence
            end
            return stats
        end

        local room

        before_each(function()
            room = create_room(main, "room@muc.meet.jitsi", "m-1")
            room.speakerStats = {}
        end)

        local function join_speaker(resource)
            local occupant = join(main, room, resource, { id = resource })
            room.speakerStats[occupant.jid] = new_speaker_stats()
            return occupant
        end

        local function speak(seconds)
            world.clock = world.clock + seconds
        end

        -- What speakerstats does when a client reports itself as the dominant speaker.
        local function becomes_dominant(occupant, silence)
            local previous = room.speakerStats.dominantSpeakerId
            if previous and previous ~= occupant.jid then
                room.speakerStats[previous]:setDominantSpeaker(false, false)
            end
            room.speakerStats[occupant.jid]:setDominantSpeaker(true, silence or false)
            room.speakerStats.dominantSpeakerId = occupant.jid
        end

        -- A presence leave: Prosody fires muc-occupant-pre-leave, where speakerstats closes the interval.
        local function leaves(occupant)
            room.speakerStats[occupant.jid]:setDominantSpeaker(false, false)
            main:fire("muc-occupant-left", { room = room, occupant = occupant })
        end

        -- A kick or ban: Prosody fires muc-occupant-left without muc-occupant-pre-leave.
        local function kicked(occupant)
            main:fire("muc-occupant-left", { room = room, occupant = occupant })
        end

        -- End: room:destroy() runs room:clear(), which fires muc-occupant-left for each occupant
        -- without muc-occupant-pre-leave, then fires muc-room-destroyed.
        local function ends(...)
            for _, occupant in ipairs({ ... }) do
                main:fire("muc-occupant-left", { room = room, occupant = occupant })
            end
            main:fire("muc-room-destroyed", { room = room })
        end

        local function left_time(occupant)
            local found
            for _, request in ipairs(world.requests) do
                local body = request.options.body
                if body.event_name == "muc-occupant-left" and body.occupant.occupant_jid == occupant.jid then
                    found = body.occupant.total_dominant_speaker_time
                end
            end
            return found
        end

        local function destroyed_times()
            local body = last_request().options.body
            assert.equal("muc-room-destroyed", body.event_name)
            local times = {}
            for _, occupant in ipairs(body.all_occupants) do
                times[occupant.id] = occupant.total_dominant_speaker_time
            end
            return times
        end

        it("counts the open interval of whoever is dominant at End", function()
            local nusrat = join_speaker("nusrat")
            local rafi = join_speaker("rafi")
            becomes_dominant(nusrat)
            speak(28)
            becomes_dominant(rafi)
            speak(28)
            ends(nusrat, rafi)

            assert.equal(28000, left_time(nusrat))
            assert.equal(28000, left_time(rafi))
            assert.same({ nusrat = 28000, rafi = 28000 }, destroyed_times())
        end)

        it("counts a speaker dominant until End and nothing for a listener never dominant", function()
            local nusrat = join_speaker("nusrat")
            local rafi = join_speaker("rafi")
            becomes_dominant(nusrat)
            speak(150)
            ends(nusrat, rafi)

            assert.same({ nusrat = 150000, rafi = 0 }, destroyed_times())
        end)

        it("counts a speaker dominant at a presence leave once", function()
            local nusrat = join_speaker("nusrat")
            local rafi = join_speaker("rafi")
            becomes_dominant(nusrat)
            speak(12)
            leaves(nusrat)
            speak(20)
            becomes_dominant(rafi)
            speak(5)
            ends(rafi)

            assert.equal(12000, left_time(nusrat))
            assert.same({ nusrat = 12000, rafi = 5000 }, destroyed_times())
        end)

        it("counts the open interval of a speaker kicked while dominant", function()
            local nusrat = join_speaker("nusrat")
            becomes_dominant(nusrat)
            speak(9)
            kicked(nusrat)

            assert.equal(9000, left_time(nusrat))
        end)

        it("sums every interval across dominance switches", function()
            local nusrat = join_speaker("nusrat")
            local rafi = join_speaker("rafi")
            becomes_dominant(nusrat)
            speak(10)
            becomes_dominant(rafi)
            speak(5)
            becomes_dominant(nusrat)
            speak(7)
            ends(nusrat, rafi)

            assert.same({ nusrat = 17000, rafi = 5000 }, destroyed_times())
        end)

        it("does not count time after the dominant speaker falls silent", function()
            local nusrat = join_speaker("nusrat")
            becomes_dominant(nusrat)
            speak(4)
            becomes_dominant(nusrat, true)
            speak(30)
            ends(nusrat)

            assert.same({ nusrat = 4000 }, destroyed_times())
        end)

        it("closes out an occupant still active when the room is destroyed", function()
            local nusrat = join_speaker("nusrat")
            becomes_dominant(nusrat)
            speak(6)
            ends()

            local occupant = last_request().options.body.all_occupants[1]
            assert.equal(6000, occupant.total_dominant_speaker_time)
            assert.is_number(occupant.left_at)
        end)
    end)

    it("copies only id, name and email without include_user_info", function()
        load({ include_user_info = false })
        local room = create_room(main, "room@muc.meet.jitsi", "m-1")
        join(main, room, "a", { id = "u1", name = "Ana", email = "e", moderator = true })

        local occupant = last_request().options.body.occupant
        assert.equal("u1", occupant.id)
        assert.is_nil(occupant.moderator)
    end)

    it("skips healthcheck rooms and the focus user", function()
        create_room(main, "__jicofo-health-check-1@muc.meet.jitsi", "m-h")
        assert.equal(0, #world.requests)

        local room = create_room(main, "room@muc.meet.jitsi", "m-1")
        local focus = { jid = "focus@auth.meet.jitsi/focus" }
        main:fire("muc-occupant-joined", { room = room, occupant = focus, origin = fake.session(nil) })
        assert.equal(1, #world.requests)
    end)

    it("reports breakout rooms against their main room", function()
        local parent = create_room(main, "room@muc.meet.jitsi", "m-1")
        parent._data.breakout_rooms_active = true
        parent._data.breakout_rooms = { ["group1@breakout.meet.jitsi"] = true }

        create_room(breakout, "group1@breakout.meet.jitsi", "b-1")

        local body = last_request().options.body
        assert.is_true(body.is_breakout)
        assert.equal("room@muc.meet.jitsi", body.room_jid)
        assert.equal("room", body.room_name)
        assert.equal("group1", body.breakout_room_id)
        assert.equal("m-1", body.meeting_id)
        assert.equal("b-1", body.breakout_meeting_id)
    end)

    it("retries on 5xx and network errors but not on 4xx", function()
        create_room(main, "room@muc.meet.jitsi", "m-1")
        local request = last_request()

        request.callback("", 503)
        local retries = 0
        for _, timer in ipairs(world.timers) do
            if timer.delay == 1 then retries = retries + 1 end
        end
        assert.equal(1, retries)

        world.timers = {}
        create_room(main, "other@muc.meet.jitsi", "m-2")
        last_request().callback("", 404)
        for _, timer in ipairs(world.timers) do
            assert.not_equal(1, timer.delay)
        end
    end)

    it("disables itself without api_prefix", function()
        load({ api_prefix = false })
        create_room(main, "room@muc.meet.jitsi", "m-1")
        assert.equal(0, #world.requests)
        assert.equal("error", world.logs[1].level)
    end)
end)
