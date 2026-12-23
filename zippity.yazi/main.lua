--- @since 26.9.1

local M = {}
local api = {}

-- Yazi's nightly builds call Cha Stat, return times as Time values, and stream directory
-- listings and reads. Yazi 26.9.1 does none of that.
local NIGHTLY = rawget(_G, "Stat") ~= nil
local Stat = rawget(_G, "Stat") or rawget(_G, "Cha")
-- The most the helper's reader returns for one request.
local READ_CHUNK = 1024 * 1024

local function seconds(time) return type(time) == "number" and time or time and time.unix end
local function stat_of(file) return NIGHTLY and file.stat or file.cha end
-- A path's own metadata, not that of a link's target. Nightly builds since 2026-11-09 have
-- fs.lstat for it, and their fs.stat follows links; older builds take a flag.
local function stat_at(url) return (fs.lstat or fs.stat or fs.cha)(url, false) end
-- What a path leads to, through any links.
local function stat_through(url)
	if fs.lstat then return fs.stat(url) end
	return fs.cha(url, true)
end

-- Members with these names open as nested archives without a content probe. Every
-- other file opens when the helper recognizes its content.
local SUFFIXES = {}
for suffix in ([[zip zipx jar apk aar cbz epub xpi ipa appx rar cbr 7z tar tgz tbz tbz2 txz
	tzst taz tar.gz tar.bz2 tar.xz tar.zst tar.lzma tar.z tar.lz4 gz bz2 xz zst lzma z lz4 iso a ar deb udeb arj cab chm cpio cramfs dmg exe lzh lha
	msi msp msm pkg xar xip rpm wim swm esd squashfs img fat ntfs ext ext2 ext3 ext4 hfs hfsx
	apfs gpt qcow qcow2 vdi vhd vhdx vmdk simg sit sitx sea lzx ace alz arc ark pak zoo]]):gmatch("%S+") do SUFFIXES[suffix] = true end

local function supported(name)
	name = name:lower()
	return SUFFIXES[name:match("%.([^.]+%.[^.]+)$") or ""] or SUFFIXES[name:match("%.([^.]+)$") or ""] or false
end
local DIRECTORY_MODE = tonumber("40555", 8)
local FILE_MODE = tonumber("100444", 8)

local context = ya.sync(function()
	local file = cx.active.current.hovered
	return file and file.url, file and stat_of(file).is_dir, cx.active.current.cwd
end)

local clipboard = ya.sync(function()
	local files = {}
	for _, current in pairs(cx.yanked) do
		files[#files + 1] = current.url
	end
	return files, cx.yanked.is_cut
end)

local selection = ya.sync(function()
	local files = {}
	for _, file in pairs(cx.active.selected) do files[#files + 1] = file.url end
	if #files == 0 and cx.active.current.hovered then files[1] = cx.active.current.hovered.url end
	return files, cx.active.current.cwd
end)

local invalidate = ya.sync(function(state, archive)
	local record = (state.archives or {})[archive]
	for key, candidate in pairs(state.archives or {}) do
		if key == archive or (record and candidate.source.archive == record.source.archive) then state.archives[key] = nil end
	end
end)

local search_entries = ya.sync(function(state, archive, query)
	local found, needle = {}, query:lower()
	local record = (state.archives or {})[archive]
	for name in pairs(record and record.entries or {}) do
		if name ~= "" and name:lower():find(needle, 1, true) then found[#found + 1] = name end
	end
	table.sort(found)
	return found
end)

local function track_cache(state, root, owner)
	state.cache_dirs = state.cache_dirs or {}
	state.cache_dirs[root] = owner
	if not state.cleanup_registered then
		state.cleanup_registered = true
		ps.sub("bye", function()
			for path in pairs(state.cache_dirs) do
				os.execute("zippity --clean-cache " .. ya.quote(path))
			end
		end)
	end
end

local password = ya.sync(function(state, archive, member)
	local passwords = (state.passwords or {})[archive] or {}
	return passwords[member or ""] or passwords[""]
end)

local remember = ya.sync(function(state, archive, member, value)
	state.passwords = state.passwords or {}
	state.passwords[archive] = state.passwords[archive] or {}
	state.passwords[archive][member or ""] = value
end)

local automatic_preview = ya.sync(function(state, archive, toggle)
	state.auto_previews = state.auto_previews or {}
	if toggle then state.auto_previews[archive] = not state.auto_previews[archive] or nil end
	return state.auto_previews[archive] == true
end)

local info = ya.sync(function(state, archive)
	local record = (state.archives or {})[archive]
	if record then
		return { source = record.source, stamps = record.stamps, encrypted = record.encrypted, hidden = record.hidden,
			preview_limit = record.preview_limit, cache = record.cache, cache_updated = record.cache_updated, edit_time = record.edit_time }
	end
end)

-- Yazi's nightly builds cancel file system jobs they no longer need, and a cancelled
-- loader never stores its listing. Its claim lapses, and another caller lists instead.
-- Each claim has its own generation, so a loader whose claim passed on changes nothing.
local CLAIM_SECONDS = 5

local claim = ya.sync(function(state, archive)
	state.loading = state.loading or {}
	local now, held = seconds(ya.time()), state.loading[archive]
	if held and held.expires > now then
		return nil
	end
	state.generation = (state.generation or 0) + 1
	state.loading[archive] = { generation = state.generation, expires = now + CLAIM_SECONDS }
	return state.generation
end)

local renew = ya.sync(function(state, archive, generation)
	local held = (state.loading or {})[archive]
	if held and held.generation == generation then held.expires = seconds(ya.time()) + CLAIM_SECONDS end
end)

-- Builds an archive's record on Yazi's main thread from the helper's line format, or from
-- the members of a pending edit session. Handing the members over as one string keeps
-- ya.sync from converting them one value at a time. Without a head it only releases the
-- claim on the archive. A loader that no longer holds the claim stores nothing.
local store = ya.sync(function(state, archive, generation, head, body, stamps, draft)
	local held = (state.loading or {})[archive]
	if not held or held.generation ~= generation then
		return false
	end
	state.loading[archive] = nil
	if not head then
		return true
	end
	local record = { source = head.source, edit_time = draft and draft.updated, preview_limit = head.preview_limit,
		hidden = head.hidden or 0, stamps = stamps, entries = { [""] = { path = "", directory = true, size = 0 } },
		children = {}, encrypted = false }
	local function add(entry)
		record.entries[entry.path] = entry
		record.encrypted = record.encrypted or entry.encrypted
		local parent = entry.path:match("^(.*)/[^/]+$") or ""
		local siblings = record.children[parent]
		if not siblings then
			siblings = {}
			record.children[parent] = siblings
		end
		siblings[#siblings + 1] = entry.path
	end
	if draft then
		for _, entry in ipairs(draft.entries) do add(entry) end
	else
		for path, flags, size, modified, mode, link in body:gmatch("([^\t\n]*)\t(%d+)\t(%d+)\t([^\t\n]*)\t(%d*)\t([^\n]*)\n") do
			flags = tonumber(flags)
			add { path = path, directory = flags & 1 ~= 0, unknown_size = flags & 2 ~= 0 or nil, encrypted = flags & 4 ~= 0,
				finder = flags & 8 ~= 0 or nil, size = tonumber(size), modified = tonumber(modified), mode = tonumber(mode),
				link = link ~= "" and link or nil }
		end
	end
	state.archives = state.archives or {}
	local previous = state.archives[archive]
	if previous and previous.source.revision == record.source.revision then
		record.cache, record.cache_updated = previous.cache, previous.cache_updated
		for path, entry in pairs(record.entries) do
			local old = previous.entries[path]
			if old then entry.backing, entry.cached_at = old.backing, old.cached_at end
		end
	end
	state.archives[archive] = record
	state.archives[record.source.archive] = record
	state.passwords = state.passwords or {}
	state.passwords[record.source.archive] = state.passwords[archive] or state.passwords[record.source.archive]
	-- A choice made under the path the user opened also holds under the archive's own path.
	state.names = state.names or {}
	if state.names[archive] ~= nil then state.names[record.source.archive] = state.names[archive] end
	return true
end)

local lookup = ya.sync(function(state, archive, member, children)
	local record = (state.archives or {})[archive]
	if record then
		if not children then return record.entries[member] end
		local result = {}
		for _, path in ipairs(record.children[member] or {}) do
			result[#result + 1] = record.entries[path]
		end
		return result
	end
end)

-- Reads patterns such as "*.jpg docs/**". A pattern without a slash is for file names, one
-- with a slash for whole paths, folder by folder. `**` as a folder stands for any number of
-- them, and any other folder or name becomes the Lua patterns of the pieces between its stars.
local function globs(text)
	local result = {}
	for word in text:lower():gmatch("%S+") do
		local parts = {}
		for part in (word .. "/"):gmatch("([^/]*)/") do
			local pieces = {}
			for piece in (part .. "*"):gmatch("([^*]*)%*") do
				pieces[#pieces + 1] = piece:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0"):gsub("%?", "[^\128-\191][\128-\191]*")
			end
			parts[#parts + 1] = part == "**" and part or pieces
		end
		result[#result + 1] = parts
	end
	return result
end

-- Whether `name` holds the pieces in order, the first at its start and the last at its end.
-- Taking each at its first place is enough, so no pattern makes this try combinations.
local function fits(name, pieces)
	if #pieces == 1 then return name:find("^" .. pieces[1] .. "$") ~= nil end
	local at = 1
	for i, piece in ipairs(pieces) do
		local _, last = name:find((i == 1 and "^" or "") .. piece .. (i == #pieces and "$" or ""), at)
		if not last then return false end
		at = last + 1
	end
	return true
end

-- Whether the names of `path` fit the parts of a pattern. After a mismatch only the last `**`
-- takes one name more.
local function matches(path, parts)
	local names = {}
	if #parts == 1 and parts[1] ~= "**" then
		names[1] = path:match("[^/]+$")
	else
		for name in path:gmatch("[^/]+") do names[#names + 1] = name end
	end
	local name, part, star, from = 1, 1, nil, nil
	while name <= #names do
		if parts[part] == "**" then
			part, star, from = part + 1, part + 1, name
		elseif parts[part] and fits(names[name], parts[part]) then
			name, part = name + 1, part + 1
		elseif star then
			from = from + 1
			name, part = from, star
		else
			return false
		end
	end
	while parts[part] == "**" do part = part + 1 end
	return part > #parts
end

-- The members inside `member`, by folder, for planning a copy in one round trip. With
-- `patterns` only the files that match one, and the folders that hold such a file.
local subtree = ya.sync(function(state, archive, member, patterns)
	local record = (state.archives or {})[archive]
	local result = {}
	local function wanted(path)
		if not patterns then return true end
		path = path:lower()
		for _, parts in ipairs(patterns) do
			if matches(path, parts) then return true end
		end
		return false
	end
	local function visit(folder)
		local list = {}
		for _, path in ipairs(record.children[folder] or {}) do
			local entry = record.entries[path]
			local kept
			if entry.directory then kept = visit(path) or not patterns else kept = wanted(path) end
			if kept then list[#list + 1] = entry end
		end
		result[folder] = list
		return #list > 0
	end
	if record then visit(member) end
	return result
end)

local secrets = ya.sync(function(state, archive)
	return (state.passwords or {})[archive] or {}
end)

local forget = ya.sync(function(state, archive)
	local source = ((state.archives or {})[archive] or {}).source
	local roots, mimes = {}, {}
	local canonical = source and source.archive or archive
	for path, owner in pairs(state.cache_dirs or {}) do
		if owner == canonical then roots[path] = true end
	end
	for key, record in pairs(state.archives or {}) do
		if key == archive or (source and record.source.archive == source.archive) then
			for member, entry in pairs(record.entries or {}) do
				if entry.backing then mimes[Url("zippity://archive/" .. key):join(member)] = "zippity/member" end
			end
			if record.cache then roots[record.cache] = true end
			state.archives[key] = nil
			if state.passwords then state.passwords[key] = nil end
			if state.auto_previews then state.auto_previews[key] = nil end
		end
	end
	if state.passwords then state.passwords[archive] = nil end
	if state.auto_previews then state.auto_previews[archive], state.auto_previews[canonical] = nil, nil end
	if next(mimes) then ya.emit("update_mimes", { updates = mimes }) end
	return roots
end)

local cache_root = ya.sync(function(state, archive, revision, root)
	local record = (state.archives or {})[archive]
	if not record or record.source.revision ~= revision then return nil end
	if root and not record.cache then
		record.cache = root
		track_cache(state, root, record.source.archive)
	end
	return record.cache
end)

local preview_path = ya.sync(function(state, root, member)
	state.preview_sequence = (state.preview_sequence or 0) + 1
	-- The member's extensions let a nested archive or a previewer recognize the copy. If
	-- they hold more than a file name should, the last one alone still tells an ARC or a
	-- self-extracting StuffIt archive, which only the name tells.
	local suffix = (member:match("[^/]*$") or ""):match("^[^.]*(%..*)$") or ""
	if #suffix > 32 or suffix:find("[^%w._-]") then suffix = suffix:match("%.%w+$") or "" end
	if #suffix > 32 then suffix = "" end
	return root .. "/member-" .. state.preview_sequence .. suffix
end)

local set_backing = ya.sync(function(state, archive, member, root, path, previous)
	local record = (state.archives or {})[archive]
	if not record or record.cache ~= root then return nil end
	local entry = record.entries[member]
	if not entry then return nil end
	if entry.backing ~= previous then return entry.backing end
	entry.backing, entry.cached_at = path, seconds(ya.time())
	record.cache_updated = entry.cached_at
	return path
end)

local cache_dirs = ya.sync(function(state, removed)
	state.cache_dirs = state.cache_dirs or {}
	if removed then state.cache_dirs[removed] = nil end
	return state.cache_dirs
end)

-- What setup() chose: the preview limit in bytes and the seconds a listing may take.
local option = ya.sync(function(state, key) return (state.options or {})[key] end)

-- Reads a setting the user changes while Yazi runs, or with `write` stores it. After
-- setup() the settings go to Yazi's saved state, which brings them back on the next start.
local setting = ya.sync(function(state, key, value, write)
	state.settings = state.settings or {}
	if write then
		state.settings[key] = value
		if state.persist then ps.pub_to(0, "@zippity", state.settings) end
	end
	return state.settings[key]
end)

-- The encoding of member names that are not UTF-8: the one chosen for `archive`, else the
-- one setup() names. With `write` it stores `label` for the archive; "" is none at all.
local names = ya.sync(function(state, archive, label, write)
	state.names = state.names or {}
	if write then
		local record = (state.archives or {})[archive]
		state.names[archive] = label
		if record then state.names[record.source.archive] = label end
		-- A listing still under way was read the old way, so it loses its claim to be stored.
		if state.loading then state.loading[archive] = nil end
	end
	local chosen = state.names[archive]
	if chosen == nil then chosen = (state.options or {}).names end
	return chosen ~= "" and chosen or nil
end)

local configure = ya.sync(function(state, opts)
	local function positive(name)
		local value = opts[name]
		if value ~= nil and (type(value) ~= "number" or value <= 0) then
			error("zippity: " .. name .. " must be a number above zero")
		end
		return value
	end
	local limit, seconds = positive("preview_limit"), positive("listing_timeout")
	-- The helper takes a day at most.
	if seconds and seconds > 86400 then error("zippity: listing_timeout must be at most 86400") end
	if opts.names ~= nil and type(opts.names) ~= "string" then error("zippity: names must be an encoding label") end
	state.options = { preview_limit = limit and math.floor(limit * 1024 * 1024), listing_timeout = seconds and math.ceil(seconds),
		names = opts.names }
	state.persist = true
	ps.sub_remote("@zippity", function(saved)
		if type(saved) == "table" then state.settings = saved end
	end)
end)

local clear_session = ya.sync(function(state)
	state.archives, state.passwords, state.auto_previews = {}, {}, {}
end)

-- Shows a running operation at the right of the header, with its share done when that
-- is known, and returns the number to name it by afterwards. Without a label the
-- operation is over. Operations that run together each keep their own label.
local progress = ya.sync(function(state, id, label, share)
	state.running = state.running or {}
	if not id then
		state.operations = (state.operations or 0) + 1
		id = state.operations
	end
	state.running[id] = label and (" [" .. label .. (share and " " .. share .. "%" or "") .. "] ")
	if not label and state.helpers then state.helpers[id] = nil end
	if not state.progress_shown then
		state.progress_shown = true
		Header:children_add(function()
			local ids, labels = {}, {}
			for running in pairs(state.running) do ids[#ids + 1] = running end
			table.sort(ids)
			for i, running in ipairs(ids) do labels[i] = state.running[running] end
			return #labels > 0 and ui.Line(table.concat(labels)):style(ui.Style():fg("cyan")) or ""
		end, 400, Header.RIGHT)
	end
	ui.render()
	return id
end)

-- Notes the process that works for the operation `id`, for `halt` to find, and tells whether
-- the operation was cancelled before it started.
local track = ya.sync(function(state, id, pid)
	state.helpers = state.helpers or {}
	local helper = state.helpers[id] or {}
	state.helpers[id], helper.pid = helper, pid
	return helper.halted
end)

local operations = ya.sync(function(state)
	local result = {}
	for id, label in pairs(state.running or {}) do result[#result + 1] = { id = id, label = label } end
	table.sort(result, function(a, b) return a.id < b.id end)
	return result
end)

local halt = ya.sync(function(state, id)
	if not (state.running or {})[id] then return end
	state.helpers = state.helpers or {}
	state.helpers[id] = state.helpers[id] or {}
	state.helpers[id].halted = true
	return state.helpers[id].pid
end)

-- Asks a helper to stop. On SIGTERM it ends its archiver and removes its partial files, which
-- Child:start_kill would leave behind.
local function terminate(pid) Command("kill"):arg(tostring(pid)):status() end

local function failure(kind, message)
	return { kind = kind, message = message }
end

local function fs_error(err)
	local kind = err.kind == "password" and "PermissionDenied" or "Other"
	local message = err.message
	if err.kind == "password" then
		message = message .. ". Run plugin zippity -- unlock, then retry"
	end
	return Error.fs { kind = kind, message = message }
end

local function notify(err)
	if err and err.kind ~= "cancelled" then
		ya.notify { title = "Zippity", content = err.message, level = "error", timeout = 8 }
	end
end

-- The plugin sends only requests its own helper accepts, so a rejected request means an
-- older helper on PATH.
local function helper_error(err)
	if err and err.kind == "request" and err.message == "Invalid JSON request" then
		return failure("dependency", "The zippity helper on PATH is older than the plugin; install both from the same release")
	end
	return err
end

-- The helper's command, which hears how long a listing may take when setup() says so.
local function helper()
	local command, seconds = Command("zippity"), option("listing_timeout")
	return seconds and command:env("ZIPPITY_LISTING_SECONDS", string.format("%d", seconds)) or command
end

local function spawn(request)
	if request.archive and request.names == nil then request.names = names(request.archive) end
	local encoded, err = ya.json_encode(request)
	if not encoded then
		return nil, failure("request", tostring(err))
	end
	local child, spawn_err = helper():stdin(Command.PIPED):stdout(Command.PIPED):stderr(Command.PIPED):spawn()
	if not child then
		return nil, failure("dependency", "Cannot start zippity; install the Rust helper on PATH: " .. tostring(spawn_err))
	end
	local ok, write_err = child:write_all(encoded)
	if ok then ok, write_err = child:flush() end
	ya.drop(child:take_stdin())
	if not ok then
		child:start_kill()
		return nil, failure("io", tostring(write_err))
	end
	return child
end

local function rpc(request, raw)
	local child, err = spawn(request)
	if not child then
		return nil, err
	end
	local output, wait_err = child:wait_with_output()
	if not output then
		return nil, failure("io", tostring(wait_err))
	end
	if not output.status.success then
		return nil, helper_error(ya.json_decode(output.stderr)) or failure("io", "Archive helper failed")
	end
	if raw then
		return output.stdout
	end
	local result, decode_err = ya.json_decode(output.stdout)
	return result, not result and failure("io", tostring(decode_err)) or nil
end

-- Lists an archive under this caller's claim. The helper prints nothing until the listing
-- is ready, so each second without a line renews the claim, and a slow listing keeps it.
local function listing(request, archive, generation)
	local child, err = spawn(request)
	if not child then
		return nil, err
	end
	local head, errors = "", ""
	while true do
		local line, event = child:read_line_with { timeout = 1000 }
		if event == 3 then
			renew(archive, generation)
		elseif event == 1 then
			errors = errors .. line
		else
			head = line or ""
			break
		end
	end
	local output, wait_err = child:wait_with_output()
	if not output then
		return nil, failure("io", tostring(wait_err))
	end
	if not output.status.success then
		return nil, helper_error(ya.json_decode(errors .. output.stderr)) or failure("io", "Archive helper failed")
	end
	return head .. output.stdout
end

local function stamp(path)
	local stat = stat_at(Url(path))
	return stat and { path = path, size = stat.len, mtime = seconds(stat.mtime), ctime = seconds(stat.ctime) }
end

local function fresh(record)
	for _, before in ipairs(record.stamps) do
		local after = stamp(before.path)
		if not after or before.size ~= after.size or before.mtime ~= after.mtime or before.ctime ~= after.ctime then
			return false
		end
	end
	return true
end

local function ensure(archive)
	local real, resolve_err = require(".actions"):resolve(api, archive)
	if not real then return nil, resolve_err end
	-- Another caller's listing gets the time a listing may take, and a little more. A
	-- compressed tar is not held to a shorter time, so the wait is never shorter either.
	for _ = 1, 20 * (math.max(option("listing_timeout") or 60, 60) + 5) do
		local record = info(archive)
		if record and fresh(record) then
			return record
		end
		local generation = claim(archive)
		if not generation then
			ya.sleep(0.05)
		else
			local text, err = listing({ op = "list", archive = real, password = password(archive), lines = true }, archive, generation)
			local split = text and text:find("\n", 1, true)
			local head = split and ya.json_decode(text:sub(1, split - 1))
			if not head then
				store(archive, generation)
				return nil, err or failure("io", "Cannot read the archive index")
			end
			-- Only multipart names depend on their folder; other archives ignore files created beside them.
			local paths, stamps = {}, {}
			if head.source.multipart then paths[1] = tostring(Url(head.source.archive).parent) end
			for _, volume in ipairs(head.source.volumes) do
				paths[#paths + 1] = volume.path
			end
			for _, path in ipairs(paths) do
				local current = stamp(path)
				if not current then
					store(archive, generation)
					return nil, failure("changed", "Archive volumes changed; reopen the archive")
				end
				stamps[#stamps + 1] = current
			end
			-- An edit session lives in the actions module's own state.
			local draft, draft_err = require(".actions"):draft(archive, head.source.revision)
			if draft_err then
				store(archive, generation)
				return nil, draft_err
			end
			-- A loader that lost its claim drops its listing and looks again.
			if store(archive, generation, head, not draft and text:sub(split + 1) or "", stamps, draft) then
				return info(archive)
			end
		end
	end
	return nil, failure("busy", "Archive index is busy; retry the operation")
end

local function is_archive(url)
	return url and url.spec.scheme == "zippity" and url.spec.domain == "archive"
end

local function address(url)
	local base = tostring(url.base.path)
	local member = tostring(url.path):sub(#base + 2)
	return base, member
end

local function locate(url)
	local archive, member = address(url)
	local record, err = ensure(archive)
	if not record then
		return nil, err
	end
	local entry = lookup(archive, member)
	if not entry then
		return nil, failure("missing", "Archive member is missing; reopen the archive")
	end
	return { archive = archive, member = member, record = record, entry = entry }
end

local function file(url, entry, record)
	local changed, modified = record.edit_time or 0, record.edit_time or 0
	for _, volume in ipairs(record.source.volumes) do
		changed = math.max(changed, volume.changed_seconds + volume.changed_nanoseconds / 1e9)
		modified = math.max(modified, volume.modified_seconds + volume.modified_nanoseconds / 1e9)
	end
	if entry.directory then
		changed = math.max(changed, record.cache_updated or 0)
		modified = math.max(modified, record.cache_updated or 0)
	else
		changed = math.max(changed, entry.cached_at or 0)
	end
	local name = entry.path:match("[^/]+$") or ""
	local stat = Stat {
		mode = entry.directory and DIRECTORY_MODE or FILE_MODE,
		kind = name:sub(1, 1) == "." and 2 or 0,
		len = entry.size,
		ctime = changed,
		mtime = entry.directory and math.max(entry.modified or 0, modified) or (entry.modified or modified),
	}
	-- Yazi 26.9.1 reads cha. Nightly reads stat and lstat, which are the same for members.
	return File { url = url, backing = entry.backing and Path.os(entry.backing), cha = stat, stat = stat, lstat = stat }
end

-- Says once per opening how many members the listing hides.
local function announce(record)
	if (record.hidden or 0) > 0 then
		ya.notify { title = "Zippity", level = "info", timeout = 6, content = string.format(
			"%d %s hidden: links, special files, or names zippity cannot use safely. They are never extracted.",
			record.hidden, record.hidden == 1 and "member is" or "members are") }
	end
end

local function prompt(archive, member)
	local value, event = ya.input {
		pos = { "center", w = 50 }, title = "Archive password", obscure = true, history = "",
	}
	if event ~= 1 then
		return false
	end
	remember(archive, member, value)
	return true
end

-- Lists an archive, asking for its password up to three times.
local function load(archive)
	for attempt = 0, 3 do
		local record, err = ensure(archive)
		if record or err.kind ~= "password" or attempt == 3 then return record, err end
		if not prompt(archive) then return nil, failure("cancelled", "Cancelled") end
	end
end

-- Optional, from init.lua: `preview_limit` in MiB, `listing_timeout` in seconds, and
-- `names`, the encoding of member names that are not UTF-8. Calling it also keeps the
-- settings chosen in the archive actions menu and the creation dialog across restarts.
function M:setup(opts) configure(opts or {}) end

function M:entry(job)
	local url, directory, cwd = context()
	local action = job.args[1] or "enter"
	if action == "leave" then return require(".actions"):leave(api, cwd) end
	if action == "auto-preview" then
		if not is_archive(cwd) then return ya.emit("forward", {}) end
		local enabled = automatic_preview(address(cwd), true)
		ya.notify { title = "Zippity", content = enabled and "Automatic previews enabled for this archive. Large files still need confirmation."
			or "Automatic previews disabled. Cached previews remain until Lock or Quit.", level = "info", timeout = 5 }
		return ya.emit("peek", { force = true })
	end
	if ({ menu=true, search=true, check=true, edit=true, add=true, rename=true, delete=true, replace=true, save=true, discard=true, create=true, quick=true, metadata=true, damaged=true, names=true, ["edit-member"]=true, ["search-text"]=true, ["extract-matching"]=true })[action] then
		return require(".actions"):entry(api, action)
	end
	if action == "paste" or action == "paste-force" then
		return self:paste(cwd, action == "paste-force")
	end
	-- Only the files: the selection's second value is the current folder.
	if action == "extract" then return self:extract_archives((selection())) end
	if action == "extract-to" then return self:extract_to(selection()) end
	if action == "cancel" then return self:cancel() end
	if action == "quit" or action == "quit-no-cwd" then
		if not require(".actions"):before_close(api) then return end
		for root in pairs(cache_dirs()) do
			local _, err = rpc { op = "clean_cache", directory = root }
			if err then notify(err) else cache_dirs(root) end
		end
		clear_session()
		return ya.emit("quit", { no_cwd_file = action == "quit-no-cwd" or is_archive(cwd) })
	end
	if action == "lock" then
		local target = is_archive(cwd) and cwd or url
		if target then
			local archive = is_archive(target) and address(target) or tostring(target.path)
			if not require(".actions"):before_close(api, archive) then return end
			require(".actions"):close_nested(api, archive)
			local failed = false
			for root in pairs(forget(archive)) do
				local _, err = rpc { op = "clean_cache", directory = root }
				if err then failed = true; notify(err) else cache_dirs(root) end
			end
			ya.emit("reveal", { Url(archive) })
			ya.notify { title = "Zippity",
				content = failed and "Password forgotten. Some member caches could not be removed."
					or "Password forgotten and member cache removed. Previewer caches may remain.",
				level = failed and "warn" or "info", timeout = 6 }
		end
		return
	end
	if action == "unlock" and not url and is_archive(cwd) then
		url, directory = cwd, true
	end
	if not url then
		return
	end
	if action == "cut" then
		if is_archive(url) then
			return notify(failure("read_only", "Archive members are read-only; use copy instead of cut"))
		end
		return ya.emit("yank", { cut = true })
	end
	if action == "unlock" then
		local archive, member
		if is_archive(url) then
			archive, member = address(url)
		else
			archive = tostring(url.path)
		end
		if directory then member = nil end
		if prompt(archive, member) then
			ya.notify { title = "Zippity", content = "Password stored for this session. Retry the preview or copy.", level = "info", timeout = 5 }
		end
		return
	end
	if is_archive(url) and not directory then
		if action == "enter" and supported(url.name or "") then
			return require(".actions"):enter_nested(api, url)
		end
		local path, err = self:materialize(url)
		if err then return notify(err) end
		-- A member that is an archive by content opens like one; others stay previews.
		if action == "enter" then
			local probe, probe_err = rpc { op = "probe", path = path }
			if probe and probe.archive then return require(".actions"):enter_nested(api, url) end
			if not probe then notify(probe_err) end
		end
		return ya.emit("refresh", {})
	end
	if directory then
		return ya.emit("enter", {})
	end
	if not url.spec.is_regular then
		return notify(failure("unsupported", "Open a local archive"))
	end
	local archive = tostring(url.path)
	local record, err = load(archive)
	-- Files open by content; an ordinary file keeps Yazi's own enter.
	if not record and err.kind == "not_archive" and action == "enter" then
		return ya.emit("enter", {})
	end
	if not record then return notify(err) end
	announce(record)
	if record.encrypted and not password(record.source.archive) then
		prompt(record.source.archive)
	end
	ya.emit("cd", { Url("zippity://archive/" .. record.source.archive) })
end

function M:materialize(url, automatic)
	local item, err = locate(url)
	if not item then return nil, err end
	if item.entry.link then return nil, failure("link", "Symbolic link to " .. item.entry.link) end
	if item.entry.encrypted and not password(item.archive, item.entry.origin or item.member) then
		if automatic then return nil, failure("password", "Press Alt-u to unlock this member, then retry the preview.") end
		if not prompt(item.archive) then return nil, failure("cancelled", "Preview cancelled") end
	end
	if item.entry.backing and stat_at(Url(item.entry.backing)) then return item.entry.backing end
	if item.entry.unknown_size or item.entry.size > (option("preview_limit") or item.record.preview_limit) then
		if automatic then return nil, failure("limit", "Large member: press Alt-p or l to confirm previewing it.") end
		local body = item.entry.unknown_size and "Its size is unknown until it is decompressed. This writes it to a private cache. Extraction does not need this preview copy."
			or string.format("This writes %.1f MiB to a private cache. Extraction does not need this preview copy.", item.entry.size / 1024 / 1024)
		if not ya.confirm {
			pos = { "center", w = 60, h = 9 }, title = "Preview large archive member?", body = body,
		} then return nil, failure("cancelled", "Preview cancelled") end
	end
	local root = cache_root(item.archive, item.record.source.revision)
	if not root then
		local created, create_err = rpc { op = "cache" }
		if not created then return nil, create_err end
		root = cache_root(item.archive, item.record.source.revision, created.path)
		if root ~= created.path then rpc { op = "clean_cache", directory = created.path } end
		if not root then return nil, failure("changed", "Archive was locked or changed") end
	end
	local previous = item.entry.backing
	local target = preview_path(root, item.member)
	-- The member cache also keeps the archive's listing, so the next preview skips listing it.
	local size, copy_err = self:extract { from = url, to = Path.os(target), overwrite = false, cache = root }
	if size == nil then return nil, failure("preview", tostring(copy_err)) end
	local backing = set_backing(item.archive, item.member, root, target, previous)
	if backing ~= target then fs.remove("file", Url(target)) end
	if not backing then return nil, failure("changed", "Archive was locked or changed") end
	return backing
end

-- No links, trash, or copies by the provider. Both Yazi versions read an empty table as
-- every option off, and nightly rejects the names Yazi 26.9.1 used.
function M:Capabilities() return {} end

function M:ReadDir(job)
	local item, err = locate(job.url)
	if item and not item.entry.directory then item, err = nil, failure("invalid", "Archive member is not a directory") end
	local files = {}
	for _, entry in ipairs(item and lookup(item.archive, item.member, true) or {}) do
		files[#files + 1] = file(job.url:join(entry.path:match("[^/]+$")), entry, item.record)
	end
	-- Nightly takes the listing, and any error, as a stream.
	if NIGHTLY then
		return ya.co(function()
			if not item then return nil, fs_error(err) end
			for _, current in ipairs(files) do coroutine.yield(current) end
		end)
	end
	if not item then return nil, fs_error(err) end
	for i, current in ipairs(files) do files[i] = { file = current, cha = current.cha } end
	return files
end

function M:File(job)
	local item, err = locate(job.url)
	if not item then return nil, fs_error(err) end
	return file(job.url, item.entry, item.record)
end

function M:Metadata(job)
	local result, err = self:File(job)
	return result and stat_of(result), err
end
M.SymlinkMetadata = M.Metadata
-- Nightly builds since 2026-11-09 ask for these by other names.
M.Stat, M.Lstat = M.Metadata, M.Metadata

function M:Revalidate(job)
	local result, err = self:File { url = job.file.url }
	if result and stat_of(result):hash(true) == stat_of(job.file):hash(true) then return nil end
	return result, err
end

function M:Open(job)
	local demand = job.demand
	if demand.write or demand.append or demand.truncate or demand.create or demand.create_new then
		return nil, Error.fs { kind = "PermissionDenied", message = "Archive members are read-only" }
	end
	local item, err = locate(job.url)
	if not item then return nil, fs_error(err) end
	if item.entry.directory then return nil, fs_error(failure("invalid", "Cannot read an archive directory as a file")) end
	if item.entry.unknown_size then
		return nil, fs_error(failure("unsupported", "This member's size is unknown until it is decompressed; copy it with y and p"))
	end
	-- Nightly takes a handle, and the helper's reader starts at any offset.
	return NIGHTLY and { id = 1, random = "read" } or 0
end

function M:Close() return true end

local function read_range(item, offset, length)
	if item.entry.input then
		return rpc({ op = "read_input", change = { kind="put", path=item.member, source=item.entry.input, stamp=item.entry.stamp }, offset=offset, length=length }, true)
	end
	return require(".actions"):reader(api, item, offset, length)
end

function M:Read(job)
	local item, err = locate(job.url)
	-- Yazi 26.9.1 asks for one range at a time.
	if job.len then
		if not item then return nil, fs_error(err) end
		local bytes, read_err = read_range(item, job.offset, job.len)
		return bytes, read_err and fs_error(read_err)
	end
	-- Nightly streams the member from an offset for as long as Yazi keeps reading.
	return ya.co(function()
		if not item then return nil, fs_error(err) end
		local offset, size = job.offset.value, item.entry.size
		while offset < size do
			local bytes, read_err = read_range(item, offset, math.min(READ_CHUNK, size - offset))
			if not bytes then return nil, fs_error(read_err) end
			if #bytes == 0 then return nil, fs_error(failure("io", "Archive member ended early")) end
			coroutine.yield(bytes)
			offset = offset + #bytes
		end
	end)
end

-- Stops the running operation, or the one the user picks from several.
function M:cancel()
	local running, choice = operations(), 1
	if #running == 0 then
		return ya.notify { title = "Zippity", content = "No archive operation is running.", level = "info", timeout = 4 }
	end
	if #running > 1 then
		local cands = {}
		for i = 1, math.min(#running, 9) do cands[i] = { on = tostring(i), desc = "Cancel" .. running[i].label } end
		choice = ya.which { cands = cands }
		if not choice then return end
	end
	local pid = halt(running[choice].id)
	if pid then terminate(pid) end
end

-- Runs a request that can take a while. The helper prints progress before its result. `shown`
-- is the operation's number in the header, by which it can be cancelled.
local function copied(request, on_bytes, shown)
	if shown and track(shown) then return nil, failure("cancelled", "Cancelled") end
	local child, spawn_err = spawn(request)
	if not child then return nil, spawn_err end
	-- A cancellation that came while the helper started found no process to stop.
	if shown and track(shown, child:id()) then terminate(child:id()) end
	local done, copy_err
	while true do
		local line, event = child:read_line()
		if event == 2 then break end
		if not line then
			child:start_kill()
			return nil, failure("io", "Cannot read archive operation progress")
		end
		local value = ya.json_decode(line)
		if event == 1 then
			copy_err = helper_error(value) or failure("io", "Archive helper failed")
		elseif value and value.bytes then
			if on_bytes then on_bytes(value.bytes) end
		elseif value then
			done = value
		end
	end
	local status = child:wait()
	-- A signal that came before the helper listened for it ended the helper without a word.
	if not copy_err and not done and shown and track(shown) then return nil, failure("cancelled", "Cancelled") end
	if copy_err or not status or not status.success or not done then
		return nil, copy_err or failure("io", "Archive operation did not complete")
	end
	return done
end

function M:extract(job)
	local item, err = locate(job.from)
	if not item then return nil, fs_error(err) end
	local protected, protected_err = require(".actions"):protected(api, item.archive)
	if not protected then return nil, fs_error(protected_err) end
	local request = { op = "copy", archive = item.record.source.archive, member = item.entry.origin or item.member,
		revision = item.record.source.revision, password = password(item.archive, item.entry.origin or item.member),
		destination = tostring(job.to), overwrite = job.overwrite ~= false, protected = #protected > 0 and protected or nil,
		preserve_metadata = job.preserve_metadata == true, cache = job.cache }
	if item.entry.input then
		request.op, request.member, request.password, request.cache = "copy_input", nil, nil, nil
		request.change = { kind="put", path=item.member, source=item.entry.input, stamp=item.entry.stamp }
	end
	local report, copy_err = copied(request)
	if not report or (report.done ~= item.entry.size and not item.entry.unknown_size) then
		return nil, fs_error(copy_err or failure("io", "Extraction did not complete"))
	end
	return report.done
end

-- Picks a free name, or the target itself when forced. `taken` holds names already planned.
local function destination(target, directory, force, taken)
	local parent, name = target.parent, target.name
	local stem = directory and name or target.stem
	local extension = not directory and target.ext and ("." .. target.ext) or ""
	for attempt = 0, 10000 do
		-- Nightly's Url() takes over a Url it receives, so pass Urls on as they are.
		local candidate = attempt == 0 and target or parent:join(stem .. "_" .. attempt .. extension)
		local existing, err = stat_at(candidate)
		if not taken[tostring(candidate)] and (force or not existing) then
			if not existing and err and err.kind ~= "NotFound" then return nil, err end
			return candidate, nil, existing
		end
	end
	return nil, fs_error(failure("limit", "Too many destination name collisions"))
end

function M:paste(cwd, force)
	if is_archive(cwd) then return require(".actions"):paste_into(api, cwd) end
	local files, cut = clipboard()
	local archives = 0
	for _, source in ipairs(files) do
		if is_archive(source) then archives = archives + 1 end
	end
	if archives == 0 then return ya.emit("paste", { force = force }) end
	if archives ~= #files then
		return notify(failure("unsupported", "Copy archive members separately from ordinary files"))
	end
	if cut then return notify(failure("read_only", "Archive members cannot be cut; use copy")) end
	if not cwd.spec.is_regular then
		return notify(failure("unsupported", "Extract archive members into a local directory"))
	end
	local targets = {}
	for _, source in ipairs(files) do targets[#targets + 1] = { source = source, target = cwd:join(source.name) } end
	return self:unpack(targets, force)
end

-- Asks for patterns and a folder, and extracts the members that match one into it.
function M:extract_matching(files, cwd)
	local value, event = ya.input { pos = { "center", w = 65 }, title = "Extract members matching, such as *.jpg docs/**", history = "" }
	local patterns = event == 1 and globs(value) or {}
	if #patterns > 0 then return self:extract_to(files, cwd, patterns) end
end

-- Asks for a folder and unpacks the selected archives into it.
function M:extract_to(files, cwd, patterns)
	local value, event = ya.input { pos = { "center", w = 65 }, title = "Extract into folder",
		value = cwd.spec.is_regular and tostring(cwd.path) or "", history = "" }
	if event ~= 1 or value == "" then return end
	-- Yazi 26.9.1 expands variables but not the home folder.
	local home = os.getenv("HOME")
	if home and (value == "~" or value:sub(1, 2) == "~/") then value = home .. value:sub(2) end
	local folder = fs.expand_url(value)
	local path = tostring(folder.path)
	if path:sub(1, 1) ~= "/" then
		if not cwd.spec.is_regular then return notify(failure("unsupported", "Name the folder by its full path")) end
		folder = cwd:join(path)
	end
	if not folder.spec.is_regular then return notify(failure("unsupported", "Extract into a local folder")) end
	local existing = stat_through(folder)
	if existing and not existing.is_dir then return notify(failure("exists", "The destination is not a folder")) end
	return self:extract_archives(files, folder, patterns)
end

-- Unpacks whole archives beside themselves, or into `folder`, which is made if it is
-- missing. A single top-level member lands as it is; several go into a folder named after
-- the archive. Free names keep existing files. `patterns` leave out what matches none.
function M:extract_archives(files, folder, patterns)
	-- Every archive opens before any folder is made, so a later failure leaves none behind.
	local plans = {}
	for _, url in ipairs(files) do
		if not url.spec.is_regular then
			return notify(failure("unsupported", "Extract whole archives from a local directory"))
		end
		local archive = tostring(url.path)
		local record, err = load(archive)
		if not record then return notify(err) end
		-- A nested archive goes by the path it is shown under, which leads to the archives around it.
		local key = require(".actions"):is_nested(archive) and archive or record.source.archive
		-- Members encrypted under plain headers list without a password but cannot be copied.
		if record.encrypted and not password(key) and not prompt(key) then return end
		local top = patterns and subtree(archive, "", patterns)[""] or lookup(archive, "", true) or {}
		if #top == 0 then return notify(failure("empty", patterns and "No member matches" or "The archive has no members to extract")) end
		plans[#plans + 1] = { url = url, record = record, top = top, key = key }
	end
	if folder and not stat_through(folder) then
		local ok, create_err = fs.create("dir_all", folder)
		if not ok then return notify(failure("extract", tostring(create_err))) end
	end
	local targets = {}
	for _, plan in ipairs(plans) do
		announce(plan.record)
		local into = folder or plan.url.parent
		if #plan.top > 1 then
			local name = require(".actions"):archive_stem(plan.url.name)
			local named, named_err = destination(into:join(name), true, false, {})
			if not named then return notify(failure("extract", tostring(named_err))) end
			local ok, create_err = fs.create("dir", named)
			if not ok then return notify(failure("extract", tostring(create_err))) end
			into = named
		end
		local root = Url("zippity://archive/" .. plan.key)
		for _, entry in ipairs(plan.top) do
			local name = entry.path:match("[^/]+$")
			targets[#targets + 1] = { source = root:join(name), target = into:join(name), patterns = patterns }
		end
	end
	return self:unpack(targets, false)
end

-- Copies archive members to local targets in as few helper requests as possible.
function M:unpack(targets, force)
	local preserve, taken, groups, order, folders = setting("preserve_metadata") == true, {}, {}, {}, {}
	-- Members of one archive that share a password go to the helper in one request.
	-- Folder metadata goes in separate requests that run after every copy, since a
	-- read-only folder would block later writes into it.
	-- Lists start empty as nil: an empty table would encode as a JSON object.
	-- `root` is the folder that link targets must stay inside: where the top-level item goes.
	local function add(item, secret, list, target, root)
		local key = list .. "\0" .. item.record.source.archive .. "\0" .. (secret or "") .. "\0" .. root
		-- A member selected twice, alone and inside a selected folder, needs a second pass.
		while list == "files" and groups[key] and groups[key].members[target.member] do key = key .. "\0" end
		if not groups[key] then
			local protected, err = require(".actions"):protected(api, item.archive)
			if not protected then return nil, fs_error(err) end
			groups[key] = { size = 0, sizes = {}, members = {}, request = { op = "copy_many", archive = item.record.source.archive,
				revision = item.record.source.revision, password = secret, overwrite = force,
				preserve_metadata = preserve, keep_damaged = setting("keep_damaged") == true, root = root, cache = item.record.cache,
				protected = #protected > 0 and protected or nil } }
			local queue = list == "files" and order or folders
			queue[#queue + 1] = groups[key]
		end
		local group = groups[key]
		group.request[list] = group.request[list] or {}
		group.request[list][#group.request[list] + 1] = target
		if list == "files" then group.members[target.member] = true end
		return group
	end
	-- Each selected item resolves its archive once and fetches what lies inside it in one
	-- round trip to the main thread, instead of several for every member.
	local function plan(source, target, root, patterns)
		local item, err = locate(source)
		if not item then return false, fs_error(err) end
		local children = item.entry.directory and subtree(item.archive, item.member, patterns) or {}
		local passwords = secrets(item.archive)
		local function copy(entry, path)
			taken[path] = true
			local member = entry.origin or entry.path
			local batch, group_err = add(item, passwords[member] or passwords[""], "files", { member = member, destination = path }, root)
			if not batch then return false, group_err end
			batch.size = batch.size + entry.size
			batch.sizes[member] = entry.size
			batch.unknown = batch.unknown or entry.unknown_size
			return true
		end
		-- `created` marks a target inside a folder this plan made, where nothing can exist yet.
		local function visit(entry, from, to, created)
			local output, existing = to, nil
			if not created or taken[tostring(to)] then
				local path_err
				output, path_err, existing = destination(to, entry.directory, force, taken)
				if not output then return false, path_err end
			end
			if not entry.directory then
				if not entry.input then return copy(entry, tostring(output.path)) end
				taken[tostring(output)] = true
				local size, copy_err = self:extract { from = from, to = output.path, overwrite = force, preserve_metadata = preserve }
				return size ~= nil, copy_err
			end
			taken[tostring(output)] = true
			if existing and (not existing.is_dir or existing.is_link) then
				return false, fs_error(failure("exists", "Destination is not a regular directory"))
			end
			if not existing then
				local ok, create_err = fs.create("dir", output)
				if not ok then return false, create_err end
			end
			local folder = tostring(output.path)
			for _, child in ipairs(children[entry.path] or {}) do
				local name = child.path:match("[^/]+$")
				local ok, child_err
				-- Files in a new folder need neither a check nor a Url, which costs the most per member.
				if not existing and not child.directory and not child.input and not taken[folder .. "/" .. name] then
					ok, child_err = copy(child, folder .. "/" .. name)
				else
					ok, child_err = visit(child, from:join(name), output:join(name), not existing)
				end
				if not ok then return false, child_err end
			end
			-- Folders with Finder metadata get it on macOS whether or not preservation is on.
			if not entry.input and entry.path ~= "" and (entry.finder or (preserve and (entry.mode or entry.modified))) then
				local batch, group_err = add(item, passwords[""], "directories", { member = entry.origin or entry.path, destination = folder }, root)
				if not batch then return false, group_err end
			end
			return true
		end
		return visit(item.entry, source, target, false)
	end
	local shown
	local function stop(err)
		if shown then progress(shown) end
		ya.emit("refresh", {})
		if err.kind == "cancelled" then
			return ya.notify { title = "Zippity", content = "Extraction cancelled. Members copied before that remain.", level = "info", timeout = 5 }
		end
		notify(failure("extract", tostring(err) .. ". Extraction stopped; earlier copies remain"))
	end
	ya.notify { title = "Zippity", content = "Extracting selected members. See the task manager for the running operation.", level = "info", timeout = 4 }
	for _, target in ipairs(targets) do
		local ok, err = plan(target.source, target.target, tostring(target.target.parent.path), target.patterns)
		if not ok then return stop(err) end
	end
	-- The header shows the share of bytes written. A retried pass writes its bytes again,
	-- so the share stops short of the whole. A member of unknown size leaves no whole to
	-- take a share of.
	local total, written, share = 0, 0, 0
	for _, batch in ipairs(order) do
		total = total + batch.size
		if batch.unknown then share = nil end
	end
	if total == 0 then share = nil end
	local function advance(bytes)
		written = written + bytes
		local now = share and math.min(99, math.floor(written * 100 / total))
		if now ~= share then
			share = now
			progress(shown, "EXTRACT", share)
		end
	end
	shown = progress(nil, "EXTRACT", share)
	-- The helper copies what it can verify and reports damaged members, members lost
	-- after damage in their solid stream, and partial copies.
	local damaged, lost, undecodable, partial, outside = {}, {}, {}, 0, 0
	for _, queue in ipairs { order, folders } do
		for _, batch in ipairs(queue) do
			local report, err = copied(batch.request, advance, shown)
			if not report then return stop(err.kind == "cancelled" and err or fs_error(err)) end
			local expected = batch.size
			for name, list in pairs { damaged = damaged, lost = lost, undecodable = undecodable } do
				for _, member in ipairs(report[name] or {}) do
					list[#list + 1] = member
					expected = expected - (batch.sizes[member] or 0)
				end
			end
			partial = partial + #(report.partial or {})
			outside = outside + #(report.skipped or {})
			if report.done ~= expected and not batch.unknown then return stop(fs_error(failure("io", "Extraction did not complete"))) end
		end
	end
	progress(shown)
	ya.emit("refresh", {})
	local links = outside > 0 and string.format(". Skipped %d %s pointing outside the destination", outside, outside == 1 and "link" or "links") or ""
	if #damaged + #lost + #undecodable > 0 then
		local skipped, counts = {}, {}
		for _, list in ipairs { damaged, lost, undecodable } do
			for _, member in ipairs(list) do skipped[#skipped + 1] = member end
		end
		if #damaged > 0 then counts[#counts + 1] = #damaged .. " damaged" end
		if #lost > 0 then counts[#counts + 1] = #lost .. " unrecoverable" end
		if #undecodable > 0 then
			counts[#counts + 1] = #undecodable .. " undecodable"
			links = links .. ". This 7zz cannot decode their compression method. Homebrew's build has no RAR decoder; the official 7-Zip build has one"
		end
		local names = table.concat(skipped, ", ", 1, math.min(#skipped, 5)) .. (#skipped > 5 and ", ..." or "")
		local saved = partial > 0 and string.format(". Saved %d unverified partial %s as .damaged", partial, partial == 1 and "copy" or "copies") or ""
		return ya.notify { title = "Zippity", level = "warn", timeout = 10, content = string.format(
			"Skipped %s %s: %s%s%s", table.concat(counts, " and "), #skipped == 1 and "member" or "members", names, saved, links) }
	end
	if outside > 0 then
		return ya.notify { title = "Zippity", level = "warn", timeout = 8, content = "Extracted the other members" .. links }
	end
	ya.notify { title = "Zippity", content = "Selected members extracted.", level = "info", timeout = 3 }
end

function M:provide(job)
	if job.op == "Absolute" or job.op == "Canonicalize" or job.op == "Casefold" then
		return job.url
	end
	local method = self[job.op]
	if method then
		return method(self, job)
	end
	return false, Error.fs { kind = "PermissionDenied", message = "Archive members are read-only" }
end

function M:fetch(job)
	return ya.co(function()
		local cached, updates = {}, {}
		for _, current in ipairs(job.files) do
			local archive, member = address(current.url)
			local entry = lookup(archive, member)
			if entry and entry.backing and stat_at(Url(entry.backing)) then
				cached[#cached + 1] = current
			else
				local mime = stat_of(current).is_dir and "folder/archive" or "zippity/member"
				if coroutine.yield(current, { mime }) then updates[current.url] = mime end
			end
		end
		if next(updates) then ya.emit("update_mimes", { updates = updates }) end
		if #cached > 0 then
			local generator = require("mime.local"):fetch(ya.dict_merge(job, { files = cached }))
			local current, result = generator()
			while current do
				current, result = generator(coroutine.yield(current, result))
			end
		end
	end)
end

function M:peek(job)
	local text = "Press Alt-p or l to preview this member.\nPress L to toggle automatic previews for this archive.\nCopy with y, then paste outside the archive."
	local archive = address(job.file.url)
	if automatic_preview(archive) then
		ya.preview_widget(job, ui.Text("Preparing preview..."):area(job.area):wrap(ui.Wrap.YES))
		local path, err = self:materialize(job.file.url, true)
		if path then return ya.emit("refresh", {}) end
		text = err.message .. "\nPress L to disable automatic previews."
	end
	ya.preview_widget(job, ui.Text(text):area(job.area):wrap(ui.Wrap.YES))
end

function M:seek() end

-- Shows what the archive holds for the hovered member, or for a folder and everything
-- below it, and the archive's own format and size.
function M:spot(job)
	local rows = {}
	local function title(text) rows[#rows + 1] = ui.Row({ text }):style(ui.Style():fg("green")) end
	local function row(label, value) rows[#rows + 1] = ui.Row { "  " .. label .. ":", value } end
	local item, err = locate(job.file.url)
	if not item then
		title("Archive member")
		row("Error", err.message)
	else
		local entry, record = item.entry, item.record
		local counted
		if record.edit_time then
			-- An edit session shows what it holds now, which the archive does not hold yet,
			-- so it has no packed sizes or checksums to show.
			counted = { files = 0, folders = 0, size = 0 }
			for _, members in pairs(entry.directory and subtree(item.archive, item.member) or { { entry } }) do
				for _, member in ipairs(members) do
					if member.directory then
						counted.folders = counted.folders + 1
					else
						counted.files, counted.size = counted.files + 1, counted.size + member.size
					end
				end
			end
		else
			counted = rpc { op = "info", archive = record.source.archive, revision = record.source.revision,
				password = password(item.archive), member = item.member, cache = record.cache }
		end
		local size = counted and counted.size or entry.size
		title(entry.directory and "Folder" or "Member")
		row("Path", item.member)
		if counted and entry.directory then
			row("Holds", string.format("%d %s, %d %s", counted.files, counted.files == 1 and "file" or "files",
				counted.folders, counted.folders == 1 and "folder" or "folders"))
		end
		row("Size", entry.unknown_size and "Unknown until decompressed" or ya.readable_size(size))
		if counted and counted.packed and size > 0 then
			row("Packed", string.format("%s, %d%%", ya.readable_size(counted.packed), math.floor(counted.packed * 100 / size + 0.5)))
		end
		if entry.modified then row("Modified", os.date("%Y-%m-%d %H:%M:%S", math.floor(entry.modified))) end
		if entry.mode then row("Mode", string.format("%o", entry.mode)) end
		if counted and counted.crc then row("CRC-32", string.format("%08X", counted.crc)) end
		if entry.encrypted then row("Encrypted", "Yes") end
		if entry.link then row("Link", entry.link) end
		local stored = 0
		for _, volume in ipairs(record.source.volumes) do stored = stored + volume.size end
		rows[#rows + 1] = ui.Row {}
		title("Archive")
		row("Format", record.source.format)
		row("Size", ya.readable_size(stored) .. (#record.source.volumes > 1 and " in " .. #record.source.volumes .. " volumes" or ""))
		if (record.hidden or 0) > 0 then row("Hidden", tostring(record.hidden)) end
	end
	ya.spot_table(job, ui.Table(rows):area(ui.Pos { "center", w = 60, h = 20 }):row(1):col(1)
		:col_style(th.spot.tbl_col):cell_style(th.spot.tbl_cell):widths { ui.Constraint.Length(14), ui.Constraint.Fill(1) })
end

api.context, api.selection, api.clipboard = context, selection, clipboard
api.rpc, api.ensure, api.load, api.locate = rpc, ensure, load, locate
api.password, api.prompt, api.notify = password, prompt, notify
api.address, api.is_archive, api.announce = address, is_archive, announce
api.invalidate, api.search_entries = invalidate, search_entries
api.track_cache, api.forget, api.cache_dirs = ya.sync(track_cache), forget, cache_dirs
api.copied = copied
api.materialize = function(url) return M:materialize(url) end
api.extract = function(job) return M:extract(job) end
api.seconds, api.stat_at, api.progress = seconds, stat_at, progress
api.setting, api.helper, api.names = setting, helper, names
api.extract_matching = function(files, cwd) return M:extract_matching(files, cwd) end

return M
