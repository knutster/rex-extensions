-- Linear issues' status, priority, assignee and title, for the Artifacts tab:
-- one GraphQL request to api.linear.app for all the keys the tab shows. The
-- API key comes from $LINEAR_API_KEY or the macOS Keychain, and reaches curl
-- through a pipe, so it never shows in a process list.
local L = {}

--- The Keychain item that holds the API key.
L.service = "rex-sidecar-linear"
--- Seconds a lookup stays fresh while the tab is open.
L.fresh = 60
--- Seconds before looking for a key again when there was none, and before
--- trying again after a failed request.
L.no_key_wait, L.error_wait = 300, 60
--- The exit code of the command when there's no API key.
L.no_key = 3

local reset, dim = "\27[0m", "\27[2m"

--- Linear's priorities, 1 to 4; 0 is none.
L.priorities = {
	{ name = "Urgent", colour = "\27[38;5;203m" },
	{ name = "High", colour = "\27[38;5;209m" },
	{ name = "Medium", colour = "\27[38;5;221m" },
	{ name = "Low", colour = "\27[38;5;245m" },
}

--- A mark for each kind of workflow state.
L.icons = {
	triage = "◇", backlog = "◌", unstarted = "○", started = "◐",
	completed = "●", canceled = "✕", duplicate = "✕",
}

local fields = "identifier title priority state { name type color } assignee { name displayName }"

--- The request's JSON body: one search for the keys' issues, by team and
--- number. A search leaves out an issue Linear doesn't have, where asking for
--- each by its key would fail the whole request. Keys come from
--- mentions.issue_key, so they're letters, digits and one dash.
function L.query(keys)
	local teams, order = {}, {}
	for _, key in ipairs(keys) do
		local team, number = key:match("^(%u[%u%d]*)%-(%d+)$")
		if team then
			if not teams[team] then
				teams[team] = {}
				order[#order + 1] = team
			end
			table.insert(teams[team], number)
		end
	end
	local filters = {}
	for _, team in ipairs(order) do
		-- Inside `or`, Linear ignores a filter of several fields unless `and`
		-- holds them.
		filters[#filters + 1] = string.format('{ and: [{ team: { key: { eq: "%s" } } }, { number: { in: [%s] } }] }', team, table.concat(teams[team], ", "))
	end
	return rex.json.encode({ query = string.format("query { issues(first: %d, filter: { or: [%s] }) { nodes { %s } } }",
		math.max(1, #keys), table.concat(filters, ", "), fields) })
end

--- The command that sends a query: sh reads the key, from $LINEAR_API_KEY or
--- the Keychain, and pipes it to curl as a header. Exits with L.no_key when
--- there's none.
function L.command(body)
	local script = table.concat({
		'key="${LINEAR_API_KEY:-$(/usr/bin/security find-generic-password -s "$2" -w 2>/dev/null)}"',
		'[ -n "$key" ] || exit ' .. L.no_key,
		"printf 'Authorization: %s\\n' \"$key\" | exec /usr/bin/curl -sS --max-time 10 -H @- -H 'Content-Type: application/json' --data-binary \"$1\" https://api.linear.app/graphql",
	}, "\n")
	return { "/bin/sh", "-c", script, "sh", body, L.service }
end

--- What a reply to L.query says about each key: a table with title, state,
--- state_type, colour, priority and assignee, or false when Linear has no such
--- issue or you can't see it. Nil and a message when the request failed as a
--- whole, such as for a wrong key.
function L.parse(text, keys)
	local ok, reply = pcall(rex.json.decode, text or "")
	if not ok or type(reply) ~= "table" then
		return nil, "Linear sent no JSON"
	end
	local data = type(reply.data) == "table" and reply.data or nil
	local nodes = data and type(data.issues) == "table" and data.issues.nodes
	if type(nodes) ~= "table" then
		local first = type(reply.errors) == "table" and reply.errors[1]
		return nil, "Linear: " .. tostring(type(first) == "table" and first.message or "no data")
	end
	local by = {}
	for _, issue in ipairs(nodes) do
		if type(issue) == "table" and type(issue.identifier) == "string" then
			by[issue.identifier] = issue
		end
	end
	local out = {}
	for _, key in ipairs(keys) do
		local issue = by[key]
		if issue then
			local state = type(issue.state) == "table" and issue.state or {}
			local who = type(issue.assignee) == "table" and issue.assignee or nil
			out[key] = {
				title = type(issue.title) == "string" and issue.title or nil,
				state = type(state.name) == "string" and state.name or nil,
				state_type = type(state.type) == "string" and state.type or nil,
				colour = type(state.color) == "string" and state.color or nil,
				priority = tonumber(issue.priority) or 0,
				assignee = who and (type(who.name) == "string" and who.name or who.displayName) or nil,
			}
		else
			out[key] = false
		end
	end
	return out
end

--- A name's initials: "Conrad Christensen" is "CC", "conrad.christensen" too.
function L.initials(name)
	local out = {}
	for word in tostring(name or ""):gmatch("[^%s%._%-@]+") do
		out[#out + 1] = word:sub(1, 1):upper()
		if #out == 2 then
			break
		end
	end
	return table.concat(out)
end

--- A "#rrggbb" colour as a terminal colour code, or nil.
local function hex(colour)
	local r, g, b = tostring(colour or ""):match("^#(%x%x)(%x%x)(%x%x)$")
	if not r then
		return nil
	end
	return string.format("\27[38;2;%d;%d;%dm", tonumber(r, 16), tonumber(g, 16), tonumber(b, 16))
end

--- An issue's state mark, in the state's colour.
function L.icon(info)
	local mark = L.icons[info.state_type or ""] or "○"
	local colour = hex(info.colour)
	return colour and (colour .. mark .. reset) or mark
end

--- What follows an issue's title: its state's name, unless `short`, then its
--- priority in its colour and its assignee's initials, split by dim dots.
function L.note(info, short)
	local parts = {}
	if not short and info.state then
		parts[#parts + 1] = dim .. info.state .. reset
	end
	local p = L.priorities[info.priority or 0]
	if p then
		parts[#parts + 1] = p.colour .. p.name .. reset
	end
	local initials = info.assignee and L.initials(info.assignee) or ""
	if initials ~= "" then
		parts[#parts + 1] = dim .. initials .. reset
	end
	return table.concat(parts, dim .. " · " .. reset)
end

return L
