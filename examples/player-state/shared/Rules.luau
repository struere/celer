-- Limits the client follows and the server enforces.
return {
	MAX_SPEED = 32, -- studs a second
	BURST = 8, -- studs a late or bunched-up packet may catch up at once
	WORLD = 2048, -- studs from the origin, on each axis
	MOVES_PER_SECOND = 20,
	SNAPSHOTS_PER_SECOND = 10,
}
