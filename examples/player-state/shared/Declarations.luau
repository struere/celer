-- Every event of this game. The server, the client, the smoke test and
-- tools/schema_check.luau all run this one function, so it may use nothing but
-- the Celer it is given: no game, no script, no yielding.
return function(Celer: any)
	local Data = Celer.Data

	return {
		-- Client to server, "let me in". Replies go to the caller only, with the
		-- id that stands for it in every snapshot.
		Join = Celer:register("Join"):Response(Data.NumberU16),

		-- Client to server: where the sender's marker is now. There is no player
		-- argument. Celer passes the sender, and a client cannot fake that.
		Move = Celer:register("Move", Data.Vector3F32),

		-- Client to server: true when the emote was accepted, false when the
		-- server does not know it.
		SetEmote = Celer:register("SetEmote", Data.string(16)):Response(Data.Boolean),

		-- Server to everyone: the public state of every player, one row each, as
		-- one array per field. Nothing private belongs in here.
		Snapshot = Celer:register(
			"Snapshot",
			Data.columns({
				id = Data.NumberU16,
				position = Data.Vector3F32,
				emote = Data.literal("none", "wave", "sit"),
			})
		),

		-- Server to one client: "your last move was refused, you are here".
		Correction = Celer:register("Correction", Data.Vector3F32),
	}
end
