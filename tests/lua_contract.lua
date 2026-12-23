local state = {}
local events, notifications, attempts, previews = {}, {}, {}, {}
local listings, listing_waits, on_listing_wait = 0, 0, nil
local copy_lines, on_copy_line, environment, last_request = {}, nil, {}, nil
ya = {
	sync = function(fn) return function(...) return fn(state, ...) end end,
	drop = function() end,
	time = function() return 1 end,
	json_encode = function(value) return value end,
	json_decode = function(value) return value end,
	emit = function(action, args) events[#events + 1] = { action = action, args = args } end,
	notify = function(value) notifications[#notifications + 1] = value end,
	preview_widget = function(_, value) previews[#previews + 1] = value.text end,
	confirm = function() error("Automatic previews must not open confirmation dialogs") end,
	input = function() error("Automatic previews must not open password dialogs") end,
}
ui = { Wrap = { YES = 1 }, Text = function(text)
	local widget = { text = text }
	function widget:area() return self end
	function widget:wrap() return self end
	return widget
end }
Error = { fs = function(value) return value end }
Url = function(path)
	local url = { path = path, spec = { scheme = "", domain = "", is_regular = true } }
	function url:join(name) return Url(self.path .. "/" .. name) end
	return url
end
cx = { active = { current = { cwd = Url("/files") } } }
Command = setmetatable({ PIPED = 1, NULL = 2 }, {
	__call = function()
		local command = {}
		function command:stdin() return self end
		function command:stdout() return self end
		function command:stderr() return self end
		function command:env(key, value) environment[key] = value; return self end
		function command:spawn()
			local child = {}
			function child:write_all(value) self.request, last_request = value, value; return true end
			function child:flush() self.flushed = true; return true end
			function child:take_stdin() assert(self.flushed); return {} end
			-- A listing prints its head line once the helper finishes.
			function child:read_line_with()
				assert(self.request.op == "list")
				if listing_waits > 0 then
					listing_waits = listing_waits - 1
					on_listing_wait()
					return nil, 3
				end
				return "HEAD\n", 0
			end
			-- A copy prints one line for each run of bytes it wrote, then its report.
			function child:read_line()
				if #copy_lines == 0 then return nil, 2 end
				on_copy_line()
				return table.remove(copy_lines, 1), 0
			end
			function child:id() return 4321 end
			function child:wait() return { success = true } end
			function child:wait_with_output()
				if self.request.op == "list" then
					listings = listings + 1
					return { status = { success = true }, stdout = "notes.txt\t0\t5\t\t\t\n", stderr = "" }
				end
				if self.request.op == "cache" then return { status = { success = true }, stdout = { path = "/editor" } } end
				assert(self.request.op == "clean_cache")
				local root = self.request.directory
				attempts[#attempts + 1] = root
				if root == "/failed" then
					return { status = { success = false }, stderr = { kind = "cache", message = "blocked" } }
				end
				return { status = { success = true }, stdout = { cleaned = true } }
			end
			return child
		end
		return command
	end,
})

local actions = dofile("zippity.yazi/actions.lua")
require = function(name) assert(name == ".actions"); return actions end
local plugin = dofile("zippity.yazi/main.lua")
for _, operation in ipairs({
	"Write", "SetLen", "SetAttrs", "CreateDir", "RemoveFile", "RemoveDir",
	"RemoveDirAll", "Rename", "Symlink", "HardLink", "Trash", "Copy", "CopyProgressive",
}) do
	local ok, err = plugin:provide { op = operation }
	assert(ok == false and err.kind == "PermissionDenied", operation)
end
for _, flag in ipairs({ "write", "append", "truncate", "create", "create_new" }) do
	local result, err = plugin:Open { demand = { [flag] = true } }
	assert(result == nil and err.kind == "PermissionDenied", flag)
end
assert(next(plugin:Capabilities()) == nil, "The provider offers no links, trash, or copies")

plugin:entry { args = { "auto-preview" } }
assert(events[#events].action == "forward", "L must retain native navigation outside archives")
local archive = "/files/example.zip"
local function member(path)
	return { path = archive .. "/" .. path, base = { path = archive }, spec = { scheme = "zippity", domain = "archive" } }
end
cx.active.current.cwd = member("")
plugin:entry { args = { "auto-preview" } }
assert(state.auto_previews[archive] and events[#events].action == "peek" and events[#events].args.force)
local materialize, requests = plugin.materialize, 0
plugin.materialize = function(_, url, automatic)
	assert(url.path == archive .. "/notes.txt" and automatic)
	requests = requests + 1
	return "/cached-preview"
end
plugin:peek { file = { url = member("notes.txt") }, area = {} }
assert(requests == 1 and events[#events].action == "refresh")
assert(state.auto_previews[archive], "Previewing must not toggle the mode")
plugin:entry { args = { "auto-preview" } }
assert(not state.auto_previews[archive])
plugin:peek { file = { url = member("notes.txt") }, area = {} }
assert(requests == 1 and previews[#previews]:match("Press L"))
plugin.materialize = materialize
state.archives = { [archive] = { source = { archive = archive, revision = "fixture" }, stamps = {}, preview_limit = 32 * 1024 * 1024,
	entries = { ["large.bin"] = { size = 33 * 1024 * 1024 }, ["locked.txt"] = { size = 1, encrypted = true } } } }
local path, err = plugin:materialize(member("large.bin"), true)
assert(not path and err.kind == "limit")
path, err = plugin:materialize(member("locked.txt"), true)
assert(not path and err.kind == "password")
fs = { cha = function() return {} end }
state.archives[archive].entries["large.bin"].backing = "/cached-preview"
assert(plugin:materialize(member("large.bin"), true) == "/cached-preview")

local cached, targets, nested = {}, {}, nil
state.archives[archive].cache = "/cache"
state.archives[archive].entries["notes.txt"] = { size = 1 }
Path = { os = function(path) return path end }
fs.cha = function(url) return cached[url.path] end
fs.remove = function(kind, url) assert(kind == "file"); cached[url.path] = nil; return true end
local extract = plugin.extract
plugin.extract = function(self, job)
	targets[#targets + 1] = job.to
	if #targets == 1 then nested = self:materialize(member("notes.txt"), true) end
	cached[job.to] = { len = 1 }
	return 1
end
local concurrent = plugin:materialize(member("notes.txt"), true)
assert(targets[1] ~= targets[2], "Concurrent previews must have separate extraction destinations")
assert(concurrent == nested and concurrent == state.archives[archive].entries["notes.txt"].backing)
assert(not cached[targets[1]] and cached[targets[2]], "Keep only the published member cache")
-- A name with a space keeps its last extension in the copy, which tells an ARC archive.
state.archives[archive].entries["backup.old copy.arc"] = { size = 1 }
plugin.extract = function(_, job) targets[#targets + 1] = job.to; cached[job.to] = { len = 1 }; return 1 end
assert(plugin:materialize(member("backup.old copy.arc"), true) and targets[#targets]:match("/member%-%d+%.arc$"), targets[#targets])
-- Even without a preview, the editor's private copy needs cleanup on Yazi's own quit.
local bye, removed
ps = { sub = function(kind, callback) assert(kind == "bye"); bye = callback end }
state.drafts = { [archive] = { revision = "fixture", changes = {} } }
cx.active.current.hovered = { url = member("notes.txt"), cha = {} }
plugin.extract = function() return nil, "Stop before opening the editor" end
plugin:entry { args = { "edit-member" } }
local execute = os.execute
ya.quote = function(path) return path end
os.execute = function(command) removed = command end
bye()
os.execute = execute
assert(removed == "zippity --clean-cache /editor")
cx.active.current.hovered = nil
plugin.extract = extract
cx.active.current.cwd = Url("/files")

state = { cache_dirs = { ["/failed"] = archive, ["/clean"] = archive }, auto_previews = { [archive] = true } }
plugin:entry { args = { "quit" } }
assert(#attempts == 2)
assert(events[#events].action == "quit")
assert(state.cache_dirs["/failed"] and not state.cache_dirs["/clean"])
assert(next(state.auto_previews) == nil)

state = {
	auto_previews = { [archive] = true },
	cache_dirs = { ["/failed"] = archive, ["/clean"] = archive },
	archives = { [archive] = { source = { archive = archive }, cache = "/failed", entries = { ["notes.txt"] = { backing = "/clean/member-1" } } } },
	passwords = { [archive] = { [""] = "fixture-password" } },
}
attempts, events, notifications = {}, {}, {}
cx.active.current.cwd = { path = archive, base = { path = archive }, spec = { scheme = "zippity", domain = "archive" } }
plugin:entry { args = { "lock" } }
assert(#attempts == 2)
assert(events[#events].action == "reveal")
assert(events[1].action == "update_mimes")
local reset_url, reset_mime = next(events[1].args.updates)
assert(reset_url.path == "zippity://archive/" .. archive .. "/notes.txt" and reset_mime == "zippity/member")
assert(not state.passwords[archive] and not state.archives[archive] and not state.auto_previews[archive])
assert(state.cache_dirs["/failed"] and not state.cache_dirs["/clean"])
assert(notifications[#notifications].level == "warn")
assert(notifications[#notifications].content:match("could not be removed"))

local staged
actions:entry({
	context = function() return Url(archive), false, Url("/files") end,
	is_archive = function(url) return url.spec.scheme == "zippity" end,
	-- Yazi addresses a local folder by its parent and name.
	address = function(url) return "/", url.path:match("[^/]+$") end,
	load = function() return { source = { archive = archive } } end,
	clipboard = function() return { Url("/files/notes.txt") }, false end,
	rpc = function(request) staged = request; return nil, { kind = "stop", message = "Stop after staging" } end,
	notify = function() end,
}, "add")
assert(staged.op == "stage" and staged.prefix == "", "Additions from outside an archive belong at its root")
-- Quick compression of several items turns a format that holds one file into its tar.
local quick
actions:entry({
	selection = function() return { Url("/files/a.txt"), Url("/files/b.txt") }, Url("/files") end,
	setting = function(key) return key == "last_format" and "gz" or nil end,
	progress = function() end,
	copied = function(request) quick = request; return { path = "/files/archive.tar.gz" } end,
}, "quick")
assert(quick.op == "create" and quick.format == "tar.gz", quick.format)
-- The menu's encoding choice is stored for the archive, whose listing then starts over.
local chosen, relisted, cleaned
ya.which = function() return 1 end
state.readers = { [archive] = { root = "/reader" } }
actions:entry({
	context = function() return Url(archive), false, Url("/files") end,
	is_archive = function() return false end,
	names = function(path, label, write) chosen = { path, label, write } end,
	invalidate = function() relisted = true end,
	rpc = function(request) cleaned = request.directory end,
	cache_dirs = function() end,
}, "names")
assert(chosen[1] == archive and chosen[2] == "shift_jis" and chosen[3] and relisted)
assert(cleaned == "/reader" and not state.readers[archive], "The reader that holds the old names ends")
for name, stem in pairs {
	["photos.zip"] = "photos", ["backup.tar.gz"] = "backup", ["logs.TAR.Z"] = "logs", ["disk.7z.001"] = "disk",
	["my.backup.part1.rar"] = "my.backup", ["my.backup.z01"] = "my.backup", [".hidden.zip"] = ".hidden", ["README"] = "README",
	["..zip"] = "..zip", ["...zip"] = "...zip", ["..tar.gz"] = "..tar.gz", ["..part1.rar"] = "..part1.rar",
} do assert(actions:archive_stem(name) == stem, name) end
local tuned = actions:compression("9 method=PPMd dict=256M word=16 solid=off")
assert(tuned.level == 9 and tuned.method == "ppmd" and tuned.dictionary == "256m" and tuned.word_size == 16 and tuned.solid == "off")
assert(actions:compression(" 5").level == 5 and not actions:compression("5").method)
for _, text in ipairs { "fast", "5 speed=fast", "5 word=x", "5 word=16.5", "5 word=-1", "5 word=1e1", "5 method" } do assert(not actions:compression(text), text) end

-- Yazi 26.9.1 lists { file, cha } pairs and reads one range per call. Nightly has Stat,
-- streams Files and member bytes from an offset, and returns times as Time values.
local shapes = "/files/shapes.zip"
local function node(path)
	local url = { path = shapes .. "/" .. path, base = { path = shapes }, spec = { scheme = "zippity", domain = "archive" } }
	function url:join(name) return node(path == "" and name or path .. "/" .. name) end
	return url
end
local big, reads = string.rep("z", 1024 * 1024 + 10), {}
actions.reader = function(_, _, _, offset, length)
	reads[#reads + 1] = { offset = offset, length = length }
	return big:sub(offset + 1, offset + length)
end
ya.co = function(fn) return coroutine.create(fn) end
local function drain(co)
	local items = {}
	while true do
		local ok, value, err = coroutine.resume(co)
		assert(ok, value)
		if coroutine.status(co) == "dead" then return items, err end
		items[#items + 1] = value
	end
end
File = function(value) return value end
for _, nightly in ipairs { false, true } do
	Stat, Cha = nil, nil
	if nightly then Stat = function(value) return value end else Cha = function(value) return value end end
	local shaped = dofile("zippity.yazi/main.lua")
	state = { archives = { [shapes] = { source = { archive = shapes, revision = "fixture", volumes = {} }, stamps = {},
		preview_limit = 32 * 1024 * 1024, cache = "/cache", children = { [""] = { "big.bin" } },
		entries = { [""] = { path = "", directory = true, size = 0 }, ["big.bin"] = { path = "big.bin", size = #big } } } } }
	assert(next(shaped:Capabilities()) == nil and shaped:Close())
	local listing, handle = shaped:ReadDir { url = node("") }, shaped:Open { url = node("big.bin"), demand = {} }
	local metadata = shaped:Metadata { url = node("big.bin") }
	assert(metadata.len == #big)
	-- Nightly builds since 2026-11-09 ask for a member's metadata as Stat and Lstat.
	for _, op in ipairs { "Metadata", "SymlinkMetadata", "Stat", "Lstat" } do
		assert(shaped:provide({ op = op, url = node("big.bin") }).len == #big, op)
	end
	reads = {}
	if nightly then
		local files, err = drain(listing)
		assert(not err and #files == 1 and files[1].stat.len == #big and files[1].stat == files[1].lstat)
		assert(handle.random == "read")
		local chunks, read_err = drain(shaped:Read { url = node("big.bin"), offset = { value = 2 } })
		assert(not read_err and table.concat(chunks) == big:sub(3))
		assert(#reads == 2 and reads[1].length == 1024 * 1024 and reads[2].offset == 1024 * 1024 + 2,
			"Each read stays within the helper's limit")
		local missing, missing_err = drain(shaped:ReadDir { url = node("absent") })
		assert(#missing == 0 and missing_err.message:match("missing"), "Listing errors arrive through the stream")
		ya.time, fs = function() return { unix = 9 } end, { stat = function() end, remove = function() return true end }
		shaped.extract = function() return #big end
		assert(shaped:materialize(node("big.bin"), true))
		assert(state.archives[shapes].entries["big.bin"].cached_at == 9, "Times cross ya.sync as numbers")
		-- Since 2026-11-09 fs.stat follows links, and fs.lstat tells what a path itself is.
		fs = { stat = function() error("fs.stat follows links") end, lstat = function() return { len = #big } end }
		assert(shaped:materialize(node("big.bin"), true) == state.archives[shapes].entries["big.bin"].backing)
		ya.time = function() return 1 end
	else
		assert(#listing == 1 and listing[1].cha.len == #big and listing[1].cha == listing[1].file.cha and handle == 0)
		assert(shaped:Read { url = node("big.bin"), offset = 2, len = 3 } == "zzz" and #reads == 1)
	end
end

-- An extraction shows the share of bytes written in the header and clears it at the end,
-- beside the label of an operation that runs at the same time.
local header, shares = nil, {}
Header = { RIGHT = 1, children_add = function(_, child) header = child end }
ui.render = function() end
ui.Line = function(text)
	local line = { text = text }
	function line:style() return self end
	return line
end
ui.Style = function()
	local style = {}
	function style:fg() return self end
	return style
end
copy_lines = { { bytes = 50 }, { bytes = 50 }, { done = 100 } }
on_copy_line = function() shares[#shares + 1] = header().text end
state = { running = { [99] = " [VERIFY] " }, archives = { [shapes] = { source = { archive = shapes, revision = "fixture", volumes = {} },
	stamps = {}, preview_limit = 1, children = { [""] = { "big.bin" } },
	entries = { [""] = { path = "", directory = true, size = 0 }, ["big.bin"] = { path = "big.bin", size = 100 } } } } }
fs = { stat = function() end }
dofile("zippity.yazi/main.lua"):unpack({ { source = node("big.bin"),
	target = { path = "/out/big.bin", name = "big.bin", stem = "big", ext = "bin", parent = { path = "/out" } } } }, false)
assert(table.concat(shares, "|") == " [EXTRACT 0%]  [VERIFY] | [EXTRACT 50%]  [VERIFY] | [EXTRACT 99%]  [VERIFY] ", table.concat(shares, "|"))
assert(header().text == " [VERIFY] ", "The extraction's label goes when it ends, and the other stays")

-- Alt-c signals the helper of a running operation, whose end then reports no error, and an
-- operation cancelled between two helpers starts no other.
local signalled, before = {}, #notifications
local command = getmetatable(Command).__call
getmetatable(Command).__call = function(self, program)
	if program ~= "kill" then return command(self, program) end
	local kill = {}
	function kill:arg(value) signalled[#signalled + 1] = value; return self end
	function kill:status() return { success = true } end
	return kill
end
local cancelling = dofile("zippity.yazi/main.lua")
state.running, state.helpers = nil, nil
copy_lines = { { bytes = 50 }, { done = 100 } }
on_copy_line = function()
	if #copy_lines == 2 then cancelling:entry { args = { "cancel" } } end
end
cx.active.current.hovered, cx.active.current.cwd = { url = Url("/files/x.zip"), stat = {}, cha = {} }, Url("/files")
cancelling:unpack({ { source = node("big.bin"),
	target = { path = "/out/big.bin", name = "big.bin", stem = "big", ext = "bin", parent = { path = "/out" } } } }, false)
assert(#signalled == 1 and signalled[1] == "4321", "The running helper gets the signal")
assert(not next(state.running) and not next(state.helpers), "A finished operation leaves nothing to cancel")
-- A helper that the signal ends before it listens says nothing, which is no failure either.
copy_lines = { { bytes = 50 } }
on_copy_line = function() cancelling:entry { args = { "cancel" } } end
cancelling:unpack({ { source = node("big.bin"),
	target = { path = "/out/big.bin", name = "big.bin", stem = "big", ext = "bin", parent = { path = "/out" } } } }, false)
assert(#signalled == 2 and notifications[#notifications].content:match("^Extraction cancelled"))
cancelling:entry { args = { "cancel" } }
assert(#signalled == 2 and notifications[#notifications].content:match("No archive operation"))
getmetatable(Command).__call = command

-- A pattern keeps the files it matches and the folders that hold one.
local extracted
state.archives[shapes].children = { [""] = { "a.JPG", "b.txt", "docs", "none" }, docs = { "docs/c.jpg", "docs/in" }, ["docs/in"] = { "docs/in/d.md" }, none = { "none/e.txt" } }
state.archives[shapes].entries = { [""] = { path = "", directory = true, size = 0 } }
for _, paths in pairs(state.archives[shapes].children) do
	for _, path in ipairs(paths) do state.archives[shapes].entries[path] = { path = path, size = 1, directory = state.archives[shapes].children[path] ~= nil } end
end
local answers
ya.input = function() return table.remove(answers, 1), 1 end
fs.cha, fs.expand_url, fs.create = function() end, function(value) return Url(value) end, function() return true end
local member_url = Url
Url = function(path)
	local inner = path:match("^zippity://archive/files/shapes%.zip/?(.*)$") or path:match("^zippity://archive//files/shapes%.zip/?(.*)$")
	return inner and node(inner) or member_url(path)
end
cancelling.unpack = function(_, targets) extracted = targets end
for pattern, tops in pairs { ["*.jpg"] = "a.JPG docs", ["docs/*"] = "docs", ["?.txt"] = "b.txt none", ["**/d.* b.t?t"] = "b.txt docs", ["**/*.jpg"] = "a.JPG docs", ["[a]*"] = "", ["docs/**/d.md"] = "docs", ["**"] = "a.JPG b.txt docs none",
	["*.t*t"] = "b.txt none", ["*/*"] = "docs none", ["b*b.txt"] = "" } do
	answers, extracted = { pattern, "/out" }, {}
	local source = Url(shapes)
	source.name, source.parent = "shapes.zip", Url("/files")
	cancelling:extract_matching({ source }, Url("/files"))
	local names = {}
	for i, target in ipairs(extracted) do names[i] = target.source.path:sub(#shapes + 2) end
	assert(table.concat(names, " ") == tops, pattern .. ": " .. table.concat(names, " "))
end
Url = member_url
-- However many stars a pattern has, a name that does not fit is refused at once.
local slow, started = string.rep("a", 200), os.clock()
state.archives[shapes].children, state.archives[shapes].entries[slow] = { [""] = { slow } }, { path = slow, size = 1 }
answers = { string.rep("*a", 30) .. "*b", "/out" }
cancelling:extract_matching({ setmetatable({ name = "shapes.zip", parent = Url("/files") }, { __index = Url(shapes) }) }, Url("/files"))
assert(os.clock() - started < 1 and notifications[#notifications].content == "No member matches")

-- setup() takes a preview limit and a listing time. After it, a changed setting goes to
-- Yazi's saved state, which hands the settings back on the next start.
local restore, published
ps = {
	sub_remote = function(kind, receive) assert(kind == "@zippity"); restore = receive end,
	pub_to = function(receiver, kind, value) assert(receiver == 0 and kind == "@zippity"); published = value end,
}
state = { cache_dirs = { ["/clean"] = shapes }, archives = { [shapes] = { source = { archive = shapes, revision = "fixture", volumes = {} },
	stamps = {}, preview_limit = 32 * 1024 * 1024, entries = { ["big.bin"] = { path = "big.bin", size = 2 * 1024 * 1024 } } } } }
local configured = dofile("zippity.yazi/main.lua")
configured:setup { preview_limit = 1, listing_timeout = 90.5 }
local large, large_err = configured:materialize(node("big.bin"), true)
assert(not large and large_err.kind == "limit", "setup() sets the preview limit")
cx.active.current.hovered = { url = Url("/files/x.zip"), stat = {}, cha = {} }
configured:entry { args = { "metadata" } }
assert(published.preserve_metadata == true, "A changed setting goes to Yazi's saved state")
restore { keep_damaged = true }
assert(state.settings.keep_damaged and not state.settings.preserve_metadata, "Saved settings come back")
cx.active.current.hovered = nil
configured:entry { args = { "quit" } }
assert(environment.ZIPPITY_LISTING_SECONDS == "91", "The helper hears how long a listing may take")
assert(not pcall(configured.setup, configured, { preview_limit = "big" }), "setup() refuses a limit that is no number")
assert(not pcall(configured.setup, configured, { listing_timeout = 90000 }), "setup() refuses more time than the helper takes")

-- A loader that Yazi cancels never stores its listing, so its claim lapses and the next
-- caller lists the archive itself.
Cha, Stat = function(value) return value end, nil
local leased = dofile("zippity.yazi/main.lua")
local lapsed, now, slept = "/files/lapsed.zip", 100, 0
ya.time = function() return now end
ya.sleep = function(duration) now, slept = now + duration, slept + duration end
ya.json_decode = function(value)
	if value ~= "HEAD" then return value end
	return { preview_limit = 1, hidden = 0, source = { archive = lapsed, revision = "fixture", volumes = { { path = lapsed,
		changed_seconds = 1, changed_nanoseconds = 0, modified_seconds = 1, modified_nanoseconds = 0 } } } }
end
fs = { stat = function() return { len = 1, mtime = 1, ctime = 1 } end }
local lapsed_url = { path = lapsed .. "/notes.txt", base = { path = lapsed }, spec = { scheme = "zippity", domain = "archive" } }
for _, case in ipairs { { held = 99, waits = false }, { held = 102, waits = true } } do
	state, listings, slept, now = { loading = { [lapsed] = { generation = 0, expires = case.held } } }, 0, 0, 100
	assert(leased:File { url = lapsed_url }, "The member resolves once the claim lapses")
	assert(listings == 1 and not state.loading[lapsed], "One caller lists the archive")
	assert((slept > 1.9) == case.waits, "Only a live claim makes the caller wait")
end
-- A caller waits for another's listing for as long as setup() lets a listing take.
state, listings, slept, now = { options = { listing_timeout = 120 }, loading = { [lapsed] = { generation = 0, expires = 200 } } }, 0, 0, 100
assert(leased:File { url = lapsed_url } and slept > 99, "A waiting caller outlasts a long listing")
-- A loader whose listing outlasts the claim renews it each second it waits for the helper.
local margins = {}
state, listings, now, listing_waits = { loading = {} }, 0, 100, 7
on_listing_wait = function()
	now = now + 1
	margins[#margins + 1] = state.loading[lapsed].expires - now
end
assert(leased:File { url = lapsed_url } and listings == 1 and #margins == 7)
for _, margin in ipairs(margins) do assert(margin > 0, "A slow listing keeps its claim") end
-- A loader whose claim passed to another caller stores nothing and lists again later.
state, listings, now, listing_waits = { loading = {} }, 0, 100, 1
on_listing_wait = function() state.loading[lapsed] = { generation = 999, expires = now + 1 } end
assert(leased:File { url = lapsed_url } and listings == 2 and not state.loading[lapsed],
	"A superseded loader drops its listing")
-- A request names the encoding chosen for the archive's old member names, also when the
-- archive was opened under another path than its own.
state, now, listing_waits = { loading = {}, names = { [lapsed] = "big5" } }, 100, 0
assert(leased:File { url = lapsed_url } and last_request.op == "list" and last_request.names == "big5")
local opened = "/files/link-to-lapsed.zip"
state, now = { loading = {}, names = { [opened] = "gbk" } }, 100
assert(leased:File { url = { path = opened .. "/notes.txt", base = { path = opened }, spec = lapsed_url.spec } })
assert(state.names[lapsed] == "gbk", "The choice follows the archive to its own path")
-- Renames are staged so that each finds its new name free, and a circle goes through a name
-- of its own.
for _, case in ipairs {
	{ { "1>2", "2>3", "3>4", "x>y" }, "x>y 3>4 2>3 1>2" },
	{ { "2>1", "3>2", "4>3" }, "2>1 3>2 4>3" },
	{ { "a>b", "b>a" }, "b>b.zippity-rename- a>b b.zippity-rename->a" },
	{ { "a>b", "b>c", "c>a", "d>e" }, "d>e c>c.zippity-rename b>c a>b c.zippity-rename>a" },
	-- A folder that moves makes way for what goes into its old name, leaves after what leaves
	-- it, and arrives before what goes into its new name.
	{ { "a>d/x", "d>e" }, "d>e a>d/x" },
	{ { "d>e", "d/x>y", "z>d" }, "d/x>y d>e z>d" },
	{ { "a>d", "b>d/y" }, "a>d b>d/y" },
	-- A folder and members inside it, all with the folder's new name.
	{ { "a>b", "a/x>b/x", "a/y>b/z" }, "a/y>a/z a>b" },
	{ { "a>b", "a/c>b/d", "a/c/x>b/d/y" }, "a/c/x>a/c/y a/c>a/d a>b" },
	{ { "a>c", "c>a", "e>a/z" }, "c>c.zippity-rename a>c c.zippity-rename>a e>a/z" },
} do
	local moves, order = {}, {}
	for i, text in ipairs(case[1]) do local from, to = text:match("(.+)>(.+)"); moves[i] = { from = from, to = to } end
	for i, change in ipairs(actions:rename_order(moves, { ["b.zippity-rename"] = true })) do order[i] = change.from .. ">" .. change.to end
	assert(table.concat(order, " ") == case[2], table.concat(order, " "))
end

-- Each of the three passwords a user may type is tried, and then the archive stays locked.
local typed, tried = 0, {}
ya.input = function() typed = typed + 1; return "password-" .. typed, 1 end
local guarded = dofile("zippity.yazi/main.lua")
state, now, notifications = { loading = {} }, 100, {}
local spawn = getmetatable(Command).__call
getmetatable(Command).__call = function(...)
	local command = spawn(...)
	local start = command.spawn
	function command:spawn()
		local child = start(self)
		function child:wait_with_output()
			tried[#tried + 1] = self.request.password or "none"
			return { status = { success = false }, stdout = "", stderr = "locked" }
		end
		function child:read_line_with() return nil, 2 end
		return child
	end
	return command
end
ya.json_decode = function(value) return value == "locked" and { kind = "password", message = "Locked" } or nil end
cx.active.current.cwd, cx.active.current.hovered = Url("/files"), { url = Url(lapsed), stat = {}, cha = {} }
guarded:entry { args = { "enter" } }
assert(table.concat(tried, " ") == "none password-1 password-2 password-3", table.concat(tried, " "))
assert(typed == 3 and #notifications == 1, "A fourth prompt is never shown")
print("Lua preview toggling, safety guards, read-only, cleanup, and provider contracts passed")
