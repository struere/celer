-- A disposable script: Probe.inScript clones it into ServerScriptService to run
-- one job on this script's own thread, then destroys it.
require(game:GetService("ReplicatedStorage"):WaitForChild("Probe")).runJob()
