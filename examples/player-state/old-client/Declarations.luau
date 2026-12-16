-- An intentional mismatch, for the schema check only: no part of the game uses
-- this file. It is what a client from before four changes would register.
return function(Celer: any)
	local Data = Celer.Data

	return {
		Join = Celer:register("Join"):Response(Data.NumberU16),
		Move = Celer:register("Move", Data.Vector3F16), -- now Vector3F32
		SetEmote = Celer:register("SetEmote", Data.string(16)), -- now has a Response
		Snapshot = Celer:register(
			"Snapshot",
			Data.columns({
				id = Data.NumberU16,
				position = Data.Vector3F32,
				emote = Data.literal("none", "wave"), -- now has "sit"
			})
		):Unreliable(), -- now reliable
		Chat = Celer:register("Chat", Data.String), -- now gone
	}
end
