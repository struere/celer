-- What one client knows: its own marker, which it moves at once, and everyone
-- else's, which it takes from the server's snapshots.

return function(Net: any, Rules: any)
	local view = {
		id = nil :: number?,
		position = Vector3.zero, -- this client's own marker
		others = {} :: { [number]: { position: Vector3, emote: string } },
	}
	local untilMove = 0
	local reported = view.position -- where the server was last told it is

	-- Connect before the first yield: Celer discards a call that finds no
	-- listener.
	Net.Snapshot.OnClientEvent:Connect(function(rows)
		if view.id == nil then
			return -- cannot tell its own row yet
		end
		local present = {}
		for i, id in rows.id do
			-- The snapshot goes to everyone, so it has this client's own row too.
			-- That row is a round trip old: using it would pull the marker back.
			-- The server sends a Correction when it disagrees.
			if id ~= view.id then
				present[id] = true
				view.others[id] = { position = rows.position[i], emote = rows.emote[i] }
			end
		end
		for id in view.others do
			if not present[id] then
				view.others[id] = nil -- left
			end
		end
	end)

	Net.Correction.OnClientEvent:Connect(function(position)
		view.position = position
		reported = position
	end)

	-- Checkout only: the 0.1.2 release has no TryInvokeServer. There, use
	-- `local id = Net.Join:InvokeServer()` and treat nil as a failure.
	function view.join(): (boolean, string?)
		local result = Net.Join:TryInvokeServer()
		if not result.Success then
			return false, result.Reason
		end
		view.id = result:Unpack()
		return true, nil
	end

	-- Says what happened: the server's answer, or that there was none.
	function view.setEmote(emote: string): string
		local result = Net.SetEmote:TryInvokeServer(emote)
		if not result.Success then
			-- "RemoteFailed" (here: too many requests) or "Timeout". The request
			-- may still have run, so only repeat what is safe to repeat.
			return `failed: {result.Reason}`
		end
		return if result:Unpack() then "accepted" else "refused"
	end

	-- Walks the marker towards `target` no faster than the server allows, and
	-- reports it a few times a second.
	function view.step(dt: number, target: Vector3)
		if view.id == nil then
			return
		end
		local offset = target - view.position
		local distance = offset.Magnitude
		if distance > 0 then
			view.position += offset * math.min(1, Rules.MAX_SPEED * dt / distance)
		end
		untilMove -= dt
		-- Not `distance > 0`: a marker that stops between two reports still has
		-- to say where it stopped.
		if untilMove <= 0 and view.position ~= reported then
			untilMove = 1 / Rules.MOVES_PER_SECOND
			reported = view.position
			Net.Move:FireServer(view.position)
		end
	end

	return view
end
