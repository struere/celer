"""A small client for Roblox Studio's MCP server (%LOCALAPPDATA%\\Roblox\\mcp.bat).

Studio must be running with the bench place open and its MCP server enabled.
Standard library only.
"""

import json
import os
import pathlib
import subprocess
import time

PLACE = "bench-courier.rbxl"


class Studio:
    def __init__(self, place: str = PLACE):
        launcher = os.path.join(os.environ["LOCALAPPDATA"], "Roblox", "mcp.bat")
        self._process = subprocess.Popen(
            ["cmd", "/c", launcher],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            encoding="utf-8",
            bufsize=1,
        )
        self._next = 0
        self._call(
            "initialize",
            {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "celer", "version": "1"}},
        )
        self._send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        self.id = self._find(place)

    def _send(self, message: dict) -> None:
        self._process.stdin.write(json.dumps(message) + "\n")
        self._process.stdin.flush()

    def _call(self, method: str, params: dict) -> dict:
        self._next += 1
        wanted = self._next
        self._send({"jsonrpc": "2.0", "id": wanted, "method": method, "params": params})
        while True:
            line = self._process.stdout.readline()
            if not line:
                raise RuntimeError("the Studio MCP server closed")
            try:
                reply = json.loads(line)
            except ValueError:
                continue
            if reply.get("id") == wanted:
                return reply

    def _text(self, name: str, arguments: dict) -> str:
        reply = self._call("tools/call", {"name": name, "arguments": arguments})
        result = reply.get("result", {})
        text = "".join(item.get("text", "") for item in result.get("content", []))
        if result.get("isError") or "error" in reply:
            raise RuntimeError(text or json.dumps(reply))
        return text

    def _find(self, place: str) -> str:
        # Studio can take a moment to register with the server.
        for _ in range(15):
            listing = self._text("list_roblox_studios", {})
            try:
                for studio in json.loads(listing)["studios"]:
                    if place in (studio.get("file"), studio.get("name")):
                        return studio["id"]
            except (ValueError, KeyError):
                pass
            time.sleep(2)
        raise RuntimeError(f"no open Studio has {place}; open it and enable Studio's MCP server")

    def tool(self, name: str, **arguments) -> str:
        return self._text(name, dict(arguments, studio_id=self.id))

    def luau(self, code: str, data=None) -> str:
        """Run Luau in the Edit datamodel. `data` arrives as the local `data`."""
        if data is not None:
            blob = json.dumps(data)
            assert "]======]" not in blob
            code = f'local data = game:GetService("HttpService"):JSONDecode([======[{blob}]======])\n{code}'
        return self.tool("execute_luau", code=code, datamodel_type="Edit")

    def push_tree(self, parent: str, name: str, source_dir) -> int:
        """Write a Rojo-style source tree as ModuleScripts at `parent`.`name`.

        `parent` is a Luau expression. Existing modules are overwritten.
        """
        root = pathlib.Path(source_dir)
        files = []
        for path in sorted(root.rglob("*.luau")):
            parts = list(path.relative_to(root).with_suffix("").parts)
            if parts[-1] == "init":
                parts = parts[:-1]
            files.append(([name] + parts, path.read_text(encoding="utf-8").replace("\r\n", "\n")))
        files.sort(key=lambda entry: len(entry[0]))
        for parts, source in files:
            self.luau(
                f"""local at = {parent}
for _, part in data.parts do
	local child = at:FindFirstChild(part)
	if not child then
		child = Instance.new("ModuleScript")
		child.Name = part
		child.Parent = at
	end
	at = child
end
at.Source = data.source
return "ok" """,
                {"parts": parts, "source": source},
            )
        return len(files)
