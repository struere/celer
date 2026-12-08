local Child = require(script.Child)
local Sibling = require(script.Sibling)
return { child = Child.value, sibling = Sibling.value, scriptName = script.Name, greeting = greeting }
