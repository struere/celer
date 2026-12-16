-- The server owns the state. Clients ask; this decides and tells everyone.

local EMOTES = { none = true, wave = true, sit = true }

return function(Net: any, Rules: any, Players: any)
	local records: { [any]: { id: number, position: Vector3, emote: string, reach: number, movedAt: number } } = {}
	local nextId = 0
	local untilSnapshot = 0

	-- A little above what an honest client sends. Calls past the limit never
	-- reach the handlers below; a request past it fails as "RemoteFailed".
	Net.Join:SetRateLimit(2, 1)
	Net.Move:SetRateLimit(Rules.MOVES_PER_SECOND * 1.5, 1)
	Net.SetEmote:SetRateLimit(3, 1)

	Net.Join.OnServerInvoke = function(player)
		local record = records[player]
		if record == nil then
			-- One id per stay. It is not reused while the server runs, so a row
			-- can never turn into another player between two snapshots.
			nextId += 1
			if nextId > 65535 then
				error("out of ids")
			end
			record = { id = nextId, position = Vector3.zero, emote = "none", reach = Rules.BURST, movedAt = os.clock() }
			records[player] = record
		end
		return record.id
	end

	local function inWorld(n: number): boolean
		return n == n and math.abs(n) <= Rules.WORLD -- NaN is not equal to itself
	end

	Net.Move.OnServerEvent:Connect(function(player, position)
		local record = records[player]
		if record == nil then
			return -- has not joined
		end
		-- The schema made sure this is a Vector3. Whether it is a place this
		-- player can be is up to the game.
		local now = os.clock()
		local reach = math.min(record.reach + (now - record.movedAt) * Rules.MAX_SPEED, Rules.BURST)
		record.movedAt = now
		local distance = (position - record.position).Magnitude
		if inWorld(position.X) and inWorld(position.Y) and inWorld(position.Z) and distance <= reach then
			record.reach = reach - distance
			record.position = position
		else
			record.reach = reach
			Net.Correction:FireClient(player, record.position) -- to the sender alone
		end
	end)

	Net.SetEmote.OnServerInvoke = function(player, emote)
		local record = records[player]
		if record == nil or not EMOTES[emote] then
			return false
		end
		record.emote = emote
		return true
	end

	Players.PlayerRemoving:Connect(function(player)
		records[player] = nil -- the next snapshot simply lacks the row
	end)

	local state = {}

	-- Call it every frame before Celer sends (PreSimulation), so that a snapshot
	-- leaves in the frame it was taken.
	function state.step(dt: number)
		untilSnapshot -= dt
		if untilSnapshot > 0 or next(records) == nil then
			return
		end
		untilSnapshot = math.max(0, untilSnapshot + 1 / Rules.SNAPSHOTS_PER_SECOND)
		local rows = { id = {}, position = {}, emote = {} }
		for _, record in records do
			table.insert(rows.id, record.id)
			table.insert(rows.position, record.position)
			table.insert(rows.emote, record.emote)
		end
		Net.Snapshot:FireAllClients(rows)
	end

	return state
end
