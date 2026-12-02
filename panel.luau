--!nonstrict
-- Interactive UI backed by the user's Rclone Mounts & Tasks project.
local backend = noctalia.pluginDir() .. "/backend.py"
local function backendArgs(operation, ...)
    local args = { "/usr/bin/python3", backend, "--config-dir", noctalia.expandPath(noctalia.getConfig("config_dir")), operation }
    for _, value in ipairs({ ... }) do table.insert(args, value) end
    return args
end
local busy = false
local mounts, tasks, bisyncs, pipelines = {}, {}, {}, {}
local activeTab = "mounts"
local returnTab = "mounts"

local function validMainTab(tab)
    return tab == "mounts" or tab == "tasks"
end

local function loadTabState()
    local fallback = { activeTab = "mounts", returnTab = "mounts" }
    local dataDir = noctalia.pluginDataDir()
    if not dataDir then return fallback end
    local raw = noctalia.readFile(dataDir .. "/panel-state.json")
    if not raw then return fallback end
    local ok, state = pcall(function() return noctalia.json.decode(raw) end)
    if not ok or type(state) ~= "table" then return fallback end
    local savedReturnTab = validMainTab(state.returnTab) and state.returnTab or fallback.returnTab
    local savedTab = validMainTab(state.activeTab) and state.activeTab or savedReturnTab
    return { activeTab = savedTab, returnTab = savedReturnTab }
end

local function saveTabState()
    local dataDir = noctalia.pluginDataDir()
    if not dataDir then return end
    local rememberedTab = validMainTab(activeTab) and activeTab or returnTab
    noctalia.writeFile(dataDir .. "/panel-state.json", noctalia.json.encode({
        activeTab = rememberedTab,
        returnTab = rememberedTab,
    }))
end
local notice = ""
local pending = nil
local loggingEnabled = false
noctalia.setUpdateInterval(15000)
local form = nil

local function pathIsRemote(path)
    path = tostring(path or "")
    return path ~= "" and not string.match(path, "^/") and not string.match(path, "^~/")
end

local function inferDirection(source, destination)
    if not source or source == "" then return "upload" end
    if not destination or destination == "" then
        return pathIsRemote(source) and "download" or "upload"
    end
    local sourceRemote = pathIsRemote(source)
    local destinationRemote = pathIsRemote(destination)
    if sourceRemote and destinationRemote then return "remote" end
    if not sourceRemote and not destinationRemote then return "local" end
    return sourceRemote and "download" or "upload"
end

local function directionLabel(direction)
    return ({ upload = "Upload", download = "Download", remote = "Remote → Remote", ["local"] = "Local → Local" })[direction] or "Transfer"
end

local function commandArg(value, placeholder)
    value = tostring(value or "")
    if value == "" then return "<" .. placeholder .. ">" end
    return "'" .. string.gsub(value, "'", "'\\''") .. "'"
end

local function formCommandPreview()
    if not form then return "" end
    local port = form.port and tostring(form.port) or "<allocated port>"
    if form.kind == "mount" then
        local cache = form.cache or { mode = "full", maxSize = "5G", maxAge = "24h", minFreeSpace = "10G" }
        local args = { "rclone", "mount", commandArg(form.remote, "remote:path"), commandArg(form.path, "mountpoint"),
            "--transfers", "8", "--checkers", "16", "--vfs-cache-mode", cache.mode or "full" }
        if cache.maxSize and cache.maxSize ~= "off" then table.insert(args, "--vfs-cache-max-size"); table.insert(args, cache.maxSize) end
        if cache.maxAge and cache.maxAge ~= "off" then table.insert(args, "--vfs-cache-max-age"); table.insert(args, cache.maxAge) end
        if cache.minFreeSpace and cache.minFreeSpace ~= "off" then table.insert(args, "--vfs-cache-min-free-space"); table.insert(args, cache.minFreeSpace) end
        if form.cacheDir then
            table.insert(args, "--cache-dir"); table.insert(args, commandArg(form.cacheDir, "managed cache directory"))
        elseif not form.id then
            table.insert(args, "--cache-dir"); table.insert(args, "<managed cache directory>")
        end
        table.insert(args, "--rc"); table.insert(args, "--rc-addr"); table.insert(args, "127.0.0.1:" .. port)
        return table.concat(args, " ")
    elseif form.transferType == "bisync" then
        return "rclone bisync " .. commandArg(form.path1, "path1") .. " " .. commandArg(form.path2, "path2") ..
            " --transfers 8 --checkers 16 --stats 1s --stats-one-line --rc --rc-addr 127.0.0.1:" .. port ..
            "\nResync adds --resync --resync-mode " .. tostring(form.resyncMode or "path1") .. "."
    else
        local targets = {}
        for line in string.gmatch((form.destinations or "") .. "\n", "([^\n]*)\n") do
            local trimmed = string.gsub(line, "^%s*(.-)%s*$", "%1")
            if trimmed ~= "" then table.insert(targets, trimmed) end
        end
        local args = { "rclone", form.transferType == "sync" and "sync" or "copy",
            commandArg(form.source, "source"), commandArg(targets[1], "destination"),
            "--transfers", "8", "--checkers", "16", "--stats", "1s", "--stats-one-line",
            "--rc", "--rc-addr", "127.0.0.1:" .. port }
        local preview = table.concat(args, " ")
        if #targets > 1 then preview ..= "\n(+ " .. (#targets - 1) .. " more destination(s), run sequentially)" end
        return preview
    end
end

local function formatBytes(value)
    local amount = tonumber(value)
    if not amount then return "—" end
    local units = { "B", "KiB", "MiB", "GiB", "TiB" }
    local index = 1
    while amount >= 1024 and index < #units do
        amount /= 1024
        index += 1
    end
    return index == 1 and string.format("%.0f %s", amount, units[index])
        or string.format("%.1f %s", amount, units[index])
end

local function formatDuration(value)
    local seconds = tonumber(value)
    if not seconds or seconds < 0 then return nil end
    seconds = math.floor(seconds)
    if seconds >= 3600 then
        return string.format("%dh %02dm", math.floor(seconds / 3600), math.floor(seconds % 3600 / 60))
    elseif seconds >= 60 then
        return string.format("%dm %02ds", math.floor(seconds / 60), seconds % 60)
    end
    return string.format("%ds", seconds)
end

local function progressLines(stats)
    if type(stats) ~= "table" then
        return { "Rclone is still running · live progress is unavailable; check its log" }
    end
    local bytes = tonumber(stats.bytes) or 0
    local total = tonumber(stats.totalBytes)
    local speed = formatBytes(stats.speed) .. "/s"
    local progress = "Transferred " .. formatBytes(bytes)
    if total and total > 0 then
        local percent = math.max(0, math.min(100, math.floor(bytes * 100 / total)))
        local filled = math.floor(percent / 10)
        progress = string.rep("▰", filled) .. string.rep("▱", 10 - filled)
            .. string.format(" %d%% · %s / %s", percent, formatBytes(bytes), formatBytes(total))
    end
    local eta = formatDuration(stats.eta)
    local summary = progress .. " · " .. speed
    if eta then summary = summary .. " · ETA " .. eta end
    summary = summary .. " · " .. tostring(stats.errors or 0) .. " errors"

    local lines = { summary }
    for index, transfer in ipairs(stats.transferring or {}) do
        if index > 4 then break end
        local name = tostring(transfer.name or "Transferring")
        local size = tonumber(transfer.size)
        local current = tonumber(transfer.bytes) or 0
        local percent = tonumber(transfer.percentage)
        if not percent and size and size > 0 then percent = current * 100 / size end
        local detail = size and size > 0
            and string.format("%s / %s", formatBytes(current), formatBytes(size))
            or formatBytes(current)
        if percent then detail = string.format("%s · %d%%", detail, math.max(0, math.min(100, math.floor(percent)))) end
        local fileSpeed = tonumber(transfer.speedAvg) or tonumber(transfer.speed)
        if fileSpeed and fileSpeed > 0 then detail = detail .. " · " .. formatBytes(fileSpeed) .. "/s" end
        table.insert(lines, string.sub(name, 1, 84) .. " · " .. detail)
    end
    local checking = stats.checking or {}
    if stats.phase == "No active file transfers" then
        table.insert(lines, "Rclone is still working · no files currently transferring")
    elseif #checking > 0 and #lines == 1 then
        table.insert(lines, "Checking " .. tostring(#checking) .. " files")
    elseif #lines == 1 and stats.phase then
        table.insert(lines, stats.phase .. " · Rclone has not exited yet")
    end
    return lines
end

local function applyRuntime(targets, updates)
    local byId = {}
    for _, item in ipairs(updates or {}) do byId[item.id] = item end
    for _, target in ipairs(targets or {}) do
        local latest = byId[target.id]
        if latest then
            for _, key in ipairs({ "mounted", "running", "status", "stats", "destination", "total", "history",
                "startedAt", "finishedAt", "exitCode", "failure", "log", "uploads", "step", "currentStepName" }) do
                target[key] = latest[key]
            end
        end
    end
end

noctalia.state.watch("rclone_status", function(snapshot)
    if type(snapshot) ~= "table" then return end
    applyRuntime(mounts, snapshot.mounts)
    applyRuntime(tasks, snapshot.tasks)
    applyRuntime(bisyncs, snapshot.bisyncs)
    applyRuntime(pipelines, snapshot.pipelines)
    render()
end)

local function decoded(result)
    local data = noctalia.json.decode(result.stdout or "")
    if result.exitCode ~= 0 or type(data) ~= "table" or data.ok == false then
        return nil, (type(data) == "table" and data.error) or "Rclone operation failed."
    end
    return data
end

local function mergeDefinitions(snapshot)
    local ok = noctalia.runAsync(backendArgs("definitions"), function(result)
        local data = decoded(result)
        if data then
            loggingEnabled = data.logging == true
            local mountById, taskById, bisyncById = {}, {}, {}
            for _, item in ipairs(data.mounts or {}) do mountById[item.id] = item end
            for _, item in ipairs(data.tasks or {}) do taskById[item.id] = item end
            for _, item in ipairs(data.bisyncs or {}) do bisyncById[item.id] = item end
            for _, item in ipairs(snapshot.mounts or {}) do
                local definition = mountById[item.id]
                if definition then
                    item.remote = definition.remote
                    item.path = definition.path
                end
            end
            for _, item in ipairs(snapshot.tasks or {}) do
                local definition = taskById[item.id]
                if definition then
                    item.source = definition.source
                    item.destinationsList = definition.destinations or {}
                    item.action = definition.action
                    item.direction = definition.direction
                    item.schedule = definition.schedule
                end
            end
            for _, item in ipairs(snapshot.bisyncs or {}) do
                local definition = bisyncById[item.id]
                if definition then
                    item.resyncMode = definition.resyncMode
                    item.schedule = definition.schedule
                end
            end
        end
        mounts, tasks, bisyncs, pipelines = snapshot.mounts or {}, snapshot.tasks or {}, snapshot.bisyncs or {}, snapshot.pipelines or {}
        busy = false
        render()
    end)
    if not ok then
        mounts, tasks, bisyncs, pipelines = snapshot.mounts or {}, snapshot.tasks or {}, snapshot.bisyncs or {}, snapshot.pipelines or {}
        busy = false
        render()
    end
end

local function loadSnapshot(message)
    if busy then return end
    busy = true
    notice = message or "Refreshing…"
    render()
    local ok = noctalia.runAsync(backendArgs("snapshot"), function(result)
        local data, err = decoded(result)
        if not data then
            busy = false
            notice = err
            render()
            return
        end
        notice = ""
        mergeDefinitions(data)
    end)
    if not ok then
        busy = false
        notice = "Could not start the Rclone status check."
        render()
    end
end

local function runBackend(operation, ...)
    if busy then return end
    busy = true
    pending = nil
    notice = "Working…"
    render()
    local argv = backendArgs(operation)
    for _, argument in ipairs({ ... }) do table.insert(argv, argument) end
    local ok = noctalia.runAsync(argv, function(result)
        busy = false
        local data, err = decoded(result)
        if not data then
            notice = err
            render()
        else
            notice = data.message or "Done"
            loadSnapshot(notice)
        end
    end)
    if not ok then
        busy = false
        notice = "Could not start the Rclone operation."
        render()
    end
end

local function beginForm(kind, item)
    pending = nil
    notice = ""
    if kind == "mount" then
        form = { kind = kind, id = item and item.id, label = item and item.label or "",
            remote = item and item.remote or "", path = item and item.path or "",
            cache = item and (item.cache or { mode = "writes" }) or { mode = "full", maxSize = "5G", maxAge = "24h", minFreeSpace = "10G" },
            cacheDir = item and item.cacheDir, port = item and item.port }
    elseif kind == "pipeline" then
        form = { kind = kind, id = item and item.id, name = item and item.name or "",
            steps = {}, scheduleFrequency = item and item.schedule and item.schedule.frequency or "off",
            scheduleTime = item and item.schedule and item.schedule.time or "09:00",
            scheduleWeekday = item and item.schedule and item.schedule.weekday or "monday" }
        for _, step in ipairs(item and item.steps or {}) do table.insert(form.steps, { type = step.type, id = step.id }) end
    else
        local transferType = kind == "bisync" and "bisync" or item and item.action or "copy"
        local sourceType = item and kind == "bisync" and "bisync" or item and "task" or nil
        local schedule = item and item.schedule or nil
        local destinations = item and item.destinationsList or {}
        local path1 = kind == "bisync" and item and item.path1 or item and item.source or ""
        local path2 = kind == "bisync" and item and item.path2 or (#destinations == 1 and destinations[1] or "")
        local direction = kind == "bisync" and inferDirection(path1, path2) or item and item.direction or "upload"
        form = { kind = "task", originalType = sourceType, transferType = transferType,
            id = item and item.id, name = item and item.name or "",
            action = transferType == "sync" and "sync" or "copy", direction = direction,
            source = kind == "bisync" and item and item.path1 or item and item.source or "",
            destinations = kind == "bisync" and item and item.path2 or table.concat(destinations, "\n"),
            path1 = path1, path2 = path2, resyncMode = item and item.resyncMode or "path1",
            port = item and item.port, scheduleFrequency = schedule and schedule.frequency or "off",
            scheduleTime = schedule and schedule.time or "09:00",
            scheduleWeekday = schedule and schedule.weekday or "monday" }
    end
    render()
end

function cancelForm()
    form = nil
    render()
end

local function scheduleForForm()
    if form.scheduleFrequency == "off" then return nil end
    local schedule = { frequency = form.scheduleFrequency, time = form.scheduleTime }
    if form.scheduleFrequency == "weekly" then schedule.weekday = form.scheduleWeekday end
    return schedule
end

function saveForm()
    if not form then return end
    local payload
    local operation
    if form.kind == "mount" then
        operation = "save-mount"
        payload = { id = form.id, label = form.label, remote = form.remote, path = form.path }
    elseif form.kind == "pipeline" then
        operation = "save-pipeline"
        local schedule = scheduleForForm()
        payload = { id = form.id, name = form.name, steps = form.steps, schedule = schedule }
    elseif form.kind == "task" then
        local schedule = scheduleForForm()
        local targetType = form.transferType
        local targetKind = targetType == "bisync" and "bisync" or "task"
        local isConversion = form.originalType ~= nil and form.originalType ~= targetKind
        if targetType == "bisync" then
            payload = { id = form.id, name = form.name, path1 = form.path1, path2 = form.path2,
                resyncMode = form.resyncMode, schedule = schedule }
            operation = isConversion and "convert-task" or "save-bisync"
        else
            local destinations = {}
            for line in string.gmatch((form.destinations or "") .. "\n", "([^\n]*)\n") do
                local trimmed = string.gsub(line, "^%s*(.-)%s*$", "%1")
                if trimmed ~= "" then table.insert(destinations, trimmed) end
            end
            payload = { id = form.id, name = form.name, action = targetType,
                direction = form.direction, source = form.source, destinations = destinations,
                schedule = schedule }
            operation = isConversion and "convert-task" or "save-task"
        end
        if isConversion then
            payload.from = form.originalType
            payload.to = targetKind
        end
    end
    runBackend(operation, noctalia.json.encode(payload))
    form = nil
end

local function askPending(kind, item)
    pending = { kind = kind, id = item.id, name = item.label or item.name,
        action = item.action, resyncMode = item.resyncMode }
    render()
end

function cancelPending()
    pending = nil
    render()
end

function confirmPending()
    if not pending then return end
    local action = pending
    if action.kind == "remove-mount" then
        runBackend("delete-mount", action.id)
    elseif action.kind == "remove-task" then
        runBackend("delete-task", action.id)
    elseif action.kind == "remove-bisync" then
        runBackend("delete-bisync", action.id)
    elseif action.kind == "remove-pipeline" then
        runBackend("delete-pipeline", action.id)
    else
        runBackend(action.kind, action.id)
    end
end

function refresh()
    pending = nil
    form = nil
    loadSnapshot("Refreshing…")
end

local reorderEntry

local function addReorderControls(controls, collection, entries, index)
    local entry = entries[index]
    if index > 1 then
        table.insert(controls, ui.button({ controlSize = "sm", glyph = "arrow-up", width = 32, tooltip = "Move up", variant = "ghost", enabled = not busy,
            onClick = function() reorderEntry(collection, entry.id, entries[index - 1].id, "before") end }))
    else
        table.insert(controls, ui.box({ width = 32, height = 32 }))
    end
    if index < #entries then
        table.insert(controls, ui.button({ controlSize = "sm", glyph = "arrow-down", width = 32, tooltip = "Move down", variant = "ghost", enabled = not busy,
            onClick = function() reorderEntry(collection, entry.id, entries[index + 1].id, "after") end }))
    else
        table.insert(controls, ui.box({ width = 32, height = 32 }))
    end
end

local function orderedTransferEntries()
    local entries = {}
    for _, item in ipairs(tasks) do table.insert(entries, { id = item.id, kind = "task", item = item, order = item.order or 999999 }) end
    for _, item in ipairs(bisyncs) do table.insert(entries, { id = item.id, kind = "bisync", item = item, order = item.order or 999999 }) end
    table.sort(entries, function(a, b) return a.order < b.order end)
    return entries
end

reorderEntry = function(collection, itemId, targetId, position)
    if busy then return end
    local entries = collection == "mounts" and mounts or orderedTransferEntries()
    local original, reordered = {}, {}
    for _, entry in ipairs(entries) do table.insert(original, entry.id) end
    for _, id in ipairs(original) do if id ~= itemId then table.insert(reordered, id) end end
    local targetIndex = nil
    for index, id in ipairs(reordered) do if id == targetId then targetIndex = index; break end end
    if not targetIndex or not table.find(original, itemId) then return end
    table.insert(reordered, position == "before" and targetIndex or targetIndex + 1, itemId)

    local function applyOrder(ids)
        local byId = {}
        if collection == "mounts" then
            for _, entry in ipairs(mounts) do byId[entry.id] = entry end
            local ordered = {}
            for _, id in ipairs(ids) do if byId[id] then table.insert(ordered, byId[id]) end end
            mounts = ordered
        else
            for _, entry in ipairs(tasks) do byId[entry.id] = entry end
            for _, entry in ipairs(bisyncs) do byId[entry.id] = entry end
            for index, id in ipairs(ids) do if byId[id] then byId[id].order = index end end
        end
    end

    applyOrder(reordered)
    busy = true
    pending = nil
    notice = ""
    render()
    local ok = noctalia.runAsync(backendArgs("reorder-entry", collection, itemId, targetId, position), function(result)
        local _, err = decoded(result)
        busy = false
        if err then
            applyOrder(original)
            notice = err
        end
        render()
    end)
    if not ok then
        busy = false
        applyOrder(original)
        notice = "Could not save the new order."
        render()
    end
end

local function pipelineChoices()
    local choices = orderedTransferEntries()
    for _, entry in ipairs(choices) do
        entry.label = entry.item.name .. (entry.kind == "bisync" and " · Bisync" or " · " .. string.upper(entry.item.action))
    end
    return choices
end

function render()
    local head = {
        ui.label({ text = activeTab == "settings" and "Rclone settings" or "Rclone", fontSize = 18, fontWeight = "bold", color = "primary", flexGrow = 1 }),
        ui.button({ controlSize = "sm", glyph = activeTab == "settings" and "arrow-left" or "settings", tooltip = activeTab == "settings" and "Back to Rclone status" or "Manage Rclone entries", variant = "ghost", enabled = not busy,
            onClick = function()
                if activeTab == "settings" then
                    activeTab = returnTab
                else
                    returnTab = activeTab
                    activeTab = "settings"
                end
                form, pending = nil, nil
                saveTabState()
                render()
            end }),
        ui.button({ controlSize = "sm", glyph = "refresh", tooltip = "Refresh status", variant = "ghost", enabled = not busy, onClick = "refresh" }),
    }
    local runningCount = 0
    for _, task in ipairs(tasks) do if task.running then runningCount += 1 end end
    for _, item in ipairs(bisyncs) do if item.running then runningCount += 1 end end
    local tabs = {
        ui.button({ controlSize = "sm", fontSize = 12, text = string.format("Mounts · %d/%d", (function() local n=0; for _, m in ipairs(mounts) do if m.mounted then n += 1 end end; return n end)(), #mounts), variant = "ghost", selected = activeTab == "mounts", onClick = function() activeTab="mounts"; returnTab="mounts"; form=nil; pending=nil; saveTabState(); render() end, flexGrow = 1 }),
        ui.button({ controlSize = "sm", fontSize = 12, text = string.format("Tasks · %d/%d", runningCount, #tasks + #bisyncs), variant = "ghost", selected = activeTab == "tasks", onClick = function() activeTab="tasks"; returnTab="tasks"; form=nil; pending=nil; saveTabState(); render() end, flexGrow = 1 }),
    }
    local addActions = {}
    if activeTab == "settings" then
        table.insert(addActions, ui.button({ controlSize = "sm", text = "Add mount", variant = "primary", width = 160, enabled = not busy, onClick = function() beginForm("mount") end }))
        table.insert(addActions, ui.button({ controlSize = "sm", text = "Add task", variant = "primary", width = 160, enabled = not busy, onClick = function() beginForm("task") end }))
        table.insert(addActions, ui.button({ controlSize = "sm", text = "Add pipeline", variant = "secondary", width = 160, enabled = not busy, onClick = function() beginForm("pipeline") end }))
    end
    local list = {}
    if notice ~= "" then table.insert(list, ui.label({ text = notice, color = "on_surface_variant", maxLines = 2 })) end

    if pending then
        local warning
        if pending.kind == "stop" then
            warning = "Stop this task? Incomplete transfers may remain."
        elseif pending.kind == "run" then
            warning = pending.action == "sync"
                and "Sync can delete destination-only files. Check the saved source and destination paths before confirming."
                or "Start this saved copy task now?"
        elseif pending.kind == "reverse" then
            warning = "Reverse swaps the source and destination for this run. " .. (pending.action == "sync" and "Sync can delete destination-only files." or "")
        elseif pending.kind == "run-bisync" then
            warning = "Run Bisync using its saved baseline? Changes and deletions may propagate in both directions. Use Resync for first-time setup."
        elseif pending.kind == "resync-bisync" then
            warning = "Resync resets the Bisync baseline and may overwrite same-named files. " .. (pending.resyncMode or "path1") .. " wins for conflicts. Review both folders first."
        elseif pending.kind == "stop-bisync" then
            warning = "Stop Bisync gracefully? The latest run may be incomplete."
        elseif pending.kind == "remove-mount" then
            warning = "Remove this saved mount definition? The cache and remote files are left untouched. It must be unmounted first."
        elseif pending.kind == "remove-bisync" then
            warning = "Remove this Bisync definition? Both folders and Rclone's saved baseline are left untouched."
        elseif pending.kind == "remove-pipeline" then
            warning = "Remove this pipeline definition? Its tasks and files will be left unchanged."
        elseif pending.kind == "run-pipeline" then
            local includesSync = false
            for _, pipeline in ipairs(pipelines) do
                if pipeline.id == pending.id then
                    for _, step in ipairs(pipeline.steps or {}) do
                        for _, task in ipairs(tasks) do
                            if step.type == "task" and step.id == task.id and task.action == "sync" then includesSync = true end
                        end
                    end
                end
            end
            warning = includesSync
                and "This pipeline runs in order and stops at the first failure. It includes Sync steps, which can delete destination-only files."
                or "Run this pipeline in order? It will stop at the first failed step."
        elseif pending.kind == "stop-pipeline" then
            warning = "Stop the pipeline and its current transfer?"
        else
            warning = "Remove this saved task and its run history? No files are changed."
        end
        table.insert(list, ui.column({ gap = 8, padding = 10, fill = "error/0.12", radius = 8 }, {
            ui.label({ text = warning, color = "error", maxLines = 3 }),
            ui.row({ gap = 8 }, {
                ui.button({ controlSize = "sm", text = "Cancel", variant = "ghost", onClick = "cancelPending" }),
                ui.button({ controlSize = "sm", text = "Confirm", variant = "destructive", enabled = not busy, onClick = "confirmPending" }),
            }),
        }))
    elseif form then
        if form.kind == "mount" then
            table.insert(list, ui.label({ text = form.id and "Edit mount" or "Add mount", fontWeight = "bold" }))
            table.insert(list, ui.label({ text = "Use remote:path and an existing empty local folder. Saving never starts a mount.", color = "on_surface_variant", maxLines = 2 }))
            table.insert(list, ui.input({ key = "mount-label", value = form.label, placeholder = "Display name", onChange = function(v) form.label = v end }))
            table.insert(list, ui.input({ key = "mount-remote", value = form.remote, placeholder = "Remote path (e.g. drive:folder)", onChange = function(v) form.remote = v; render() end }))
            table.insert(list, ui.input({ key = "mount-path", value = form.path, placeholder = "Local mountpoint (absolute or ~/...)", onChange = function(v) form.path = v; render() end }))
        elseif form.kind == "pipeline" then
            table.insert(list, ui.label({ text = form.id and "Edit pipeline" or "Add pipeline", fontWeight = "bold" }))
            table.insert(list, ui.label({ text = "Run saved tasks in sequence. The pipeline stops at the first failed step.", color = "on_surface_variant", maxLines = 2 }))
            table.insert(list, ui.label({ text = "For a scheduled pipeline, turn off schedules on its individual steps.", color = "on_surface_variant", maxLines = 2 }))
            table.insert(list, ui.label({ text = "Resync any Bisync step once before including it in a pipeline.", color = "on_surface_variant", maxLines = 2 }))
            table.insert(list, ui.input({ key = "pipeline-name", value = form.name, placeholder = "Pipeline name", onChange = function(v) form.name = v end }))
            local choices = pipelineChoices()
            if #choices == 0 then table.insert(list, ui.label({ text = "Create at least one Copy, Sync, or Bisync task first.", color = "on_surface_variant" })) end
            for index, step in ipairs(form.steps) do
                local selected = 0
                local options = {}
                for choiceIndex, choice in ipairs(choices) do
                    table.insert(options, choice.label)
                    if choice.kind == step.type and choice.id == step.id then selected = choiceIndex - 1 end
                end
                table.insert(list, ui.row({ gap = 6, align = "center" }, {
                    ui.label({ text = "Step " .. index, width = 48, color = "on_surface_variant" }),
                    ui.select({ options = options, selectedIndex = selected, width = 250,
                        onChange = function(v) local choice = choices[tonumber(v) + 1]; if choice then form.steps[index] = { type = choice.kind, id = choice.id } end end }),
                    ui.button({ controlSize = "sm", text = index > 1 and "↑" or " ", variant = "ghost", enabled = not busy and index > 1,
                        tooltip = "Move step up", onClick = function() form.steps[index], form.steps[index - 1] = form.steps[index - 1], form.steps[index]; render() end }),
                    ui.button({ controlSize = "sm", text = index < #form.steps and "↓" or " ", variant = "ghost", enabled = not busy and index < #form.steps,
                        tooltip = "Move step down", onClick = function() form.steps[index], form.steps[index + 1] = form.steps[index + 1], form.steps[index]; render() end }),
                    ui.button({ controlSize = "sm", text = "×", variant = "ghost", tooltip = "Remove step", onClick = function() table.remove(form.steps, index); render() end }),
                }))
            end
            table.insert(list, ui.button({ controlSize = "sm", text = "Add step", variant = "secondary", enabled = #choices > 0,
                onClick = function() if choices[1] then table.insert(form.steps, { type = choices[1].kind, id = choices[1].id }); render() end end }))
            table.insert(list, ui.select({ options = { "Automatic schedule · Off", "Daily", "Weekly" },
                selectedIndex = form.scheduleFrequency == "daily" and 1 or form.scheduleFrequency == "weekly" and 2 or 0,
                onChange = function(v) form.scheduleFrequency = tonumber(v) == 1 and "daily" or tonumber(v) == 2 and "weekly" or "off"; render() end }))
            if form.scheduleFrequency ~= "off" then
                table.insert(list, ui.input({ key = "pipeline-schedule-time", value = form.scheduleTime,
                    placeholder = "Time (24-hour local time, HH:MM)", onChange = function(v) form.scheduleTime = v end }))
                if form.scheduleFrequency == "weekly" then
                    local weekdays = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }
                    local selected = 0
                    for index, day in ipairs(weekdays) do if string.lower(day) == form.scheduleWeekday then selected = index - 1 end end
                    table.insert(list, ui.select({ options = weekdays, selectedIndex = selected,
                        onChange = function(v) form.scheduleWeekday = string.lower(weekdays[tonumber(v) + 1]) end }))
                end
            end
        elseif form.kind == "task" then
            local isBisync = form.transferType == "bisync"
            table.insert(list, ui.label({ text = form.id and "Edit task" or "Add task", fontWeight = "bold" }))
            table.insert(list, ui.input({ key = "task-name", value = form.name, placeholder = "Task name", onChange = function(v) form.name = v end }))
            table.insert(list, ui.label({ text = "Task type", color = "on_surface_variant" }))
            local destinationCount = 0
            for line in string.gmatch((form.destinations or "") .. "\n", "([^\n]*)\n") do
                if string.gsub(line, "^%s*(.-)%s*$", "%1") ~= "" then destinationCount += 1 end
            end
            local canConvertToBisync = form.originalType ~= "task" or isBisync or destinationCount == 1
            local typeOptions = canConvertToBisync and { "Copy", "Sync", "Bisync" } or { "Copy", "Sync" }
            local typeValues = canConvertToBisync and { "copy", "sync", "bisync" } or { "copy", "sync" }
            local typeIndex = 0
            for index, value in ipairs(typeValues) do
                if value == form.transferType then typeIndex = index - 1 end
            end
            table.insert(list, ui.select({ options = typeOptions, selectedIndex = typeIndex,
                onChange = function(v)
                    local nextType = typeValues[tonumber(v) + 1]
                    if nextType == "bisync" and form.transferType ~= "bisync" then
                        local selectedDestination = ""
                        for line in string.gmatch((form.destinations or "") .. "\n", "([^\n]*)\n") do
                            local trimmed = string.gsub(line, "^%s*(.-)%s*$", "%1")
                            if trimmed ~= "" then selectedDestination = trimmed; break end
                        end
                        form.path1, form.path2 = form.source, selectedDestination
                    elseif form.transferType == "bisync" and nextType ~= "bisync" then
                        form.source, form.destinations = form.path1, form.path2
                        form.direction = inferDirection(form.path1, form.path2)
                    end
                    form.transferType = nextType
                    form.action = nextType
                    render()
                end }))
            if form.originalType == "task" and not isBisync and destinationCount > 1 then
                table.insert(list, ui.label({ text = "Bisync needs one destination. Save other destinations in a separate Copy/Sync task, then convert this single-destination task.", color = "on_surface_variant", maxLines = 2 }))
            end
            if isBisync then
                table.insert(list, ui.label({ text = "Both folders must exist and must not overlap. Resync before the next scheduled run to establish the baseline.", color = "on_surface_variant", maxLines = 3 }))
                table.insert(list, ui.input({ key = "task-path1", value = form.path1, placeholder = "Path 1 (absolute local folder or remote:path)", onChange = function(v) form.path1 = v; render() end }))
                table.insert(list, ui.input({ key = "task-path2", value = form.path2, placeholder = "Path 2 (absolute local folder or remote:path)", onChange = function(v) form.path2 = v; render() end }))
                local modes = { "Path 1", "Path 2", "Newer", "Older", "Larger", "Smaller" }
                local modeValues = { "path1", "path2", "newer", "older", "larger", "smaller" }
                local modeIndex = 0
                for index, value in ipairs(modeValues) do
                    if value == form.resyncMode then modeIndex = index - 1 end
                end
                table.insert(list, ui.label({ text = "Resync conflict preference", color = "on_surface_variant" }))
                table.insert(list, ui.select({ options = modes, selectedIndex = modeIndex,
                    onChange = function(v) form.resyncMode = modeValues[tonumber(v) + 1]; render() end }))
            else
                table.insert(list, ui.label({ text = "Destinations run sequentially. Copy preserves destination-only files; Sync may delete them. Saving never starts a transfer.", color = "on_surface_variant", maxLines = 3 }))
                local directionOptions = { "Local → Remote (Upload)", "Remote → Local (Download)", "Remote → Remote", "Local → Local" }
                local directionValues = { "upload", "download", "remote", "local" }
                local directionIndex = 0
                for index, value in ipairs(directionValues) do
                    if value == form.direction then directionIndex = index - 1 end
                end
                table.insert(list, ui.select({ options = directionOptions, selectedIndex = directionIndex,
                    onChange = function(v) form.direction = directionValues[tonumber(v) + 1] end }))
                table.insert(list, ui.input({ key = "task-source", value = form.source, placeholder = "Source (local path or remote:path)", onChange = function(v) form.source = v; render() end }))
                table.insert(list, ui.label({ text = "Destinations · one per line", color = "on_surface_variant" }))
                table.insert(list, ui.input({ key = "task-destinations", value = form.destinations, placeholder = "One local path or remote:path per line", multiline = true, height = 110, onChange = function(v) form.destinations = v; render() end }))
            end
            table.insert(list, ui.select({ options = { "Automatic schedule · Off", "Daily", "Weekly" },
                selectedIndex = form.scheduleFrequency == "daily" and 1 or form.scheduleFrequency == "weekly" and 2 or 0,
                onChange = function(v)
                    form.scheduleFrequency = tonumber(v) == 1 and "daily" or tonumber(v) == 2 and "weekly" or "off"
                    render()
                end }))
            if form.scheduleFrequency ~= "off" then
                table.insert(list, ui.input({ key = "task-schedule-time", value = form.scheduleTime,
                    placeholder = "Time (24-hour local time, HH:MM)", onChange = function(v) form.scheduleTime = v end }))
                if form.scheduleFrequency == "weekly" then
                    local weekdays = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }
                    local selected = 0
                    for index, day in ipairs(weekdays) do
                        if string.lower(day) == form.scheduleWeekday then selected = index - 1 end
                    end
                    table.insert(list, ui.select({ options = weekdays, selectedIndex = selected,
                        onChange = function(v) form.scheduleWeekday = string.lower(weekdays[tonumber(v) + 1]) end }))
                end
            end
        end
        if form.kind == "mount" or form.kind == "task" then
            table.insert(list, ui.row({ gap = 8, align = "center", justify = "space_between" }, {
                ui.label({ text = "Command", fontSize = 11, color = "on_surface_variant" }),
                ui.button({ controlSize = "sm", text = "Copy", glyph = "copy", variant = "ghost",
                    tooltip = "Copy the rclone command to the clipboard",
                    onClick = function()
                        local copied = noctalia.copyToClipboard(formCommandPreview(), "text/plain")
                        notice = copied and "Command copied to clipboard" or "Could not copy command to clipboard"
                        render()
                    end }),
            }))
            table.insert(list, ui.column({ fill = "surface_container", radius = 6, paddingV = 6, paddingH = 8 }, {
                ui.label({ text = formCommandPreview(), fontFamily = "monospace", fontSize = 11, color = "on_surface_variant", maxLines = 3 }),
            }))
        end
        table.insert(list, ui.row({ gap = 8 }, {
            ui.button({ controlSize = "sm", text = "Save", glyph = "device-floppy", variant = "primary", enabled = not busy and (form.kind ~= "pipeline" or #form.steps > 0), onClick = "saveForm" }),
            ui.button({ controlSize = "sm", text = "Cancel", variant = "ghost", enabled = not busy, onClick = "cancelForm" }),
        }))
    elseif activeTab == "settings" then
        table.insert(list, ui.label({ text = "Manage entries", fontWeight = "bold" }))
        table.insert(list, ui.label({ text = "Create, edit, reorder, or remove saved definitions here. Running entries must be stopped before editing or removal.", color = "on_surface_variant", maxLines = 2 }))
        table.insert(list, ui.label({ text = "Mounts", fontWeight = "bold", color = "primary" }))
        if #mounts == 0 then table.insert(list, ui.label({ text = "No mounts configured.", color = "on_surface_variant" })) end
        for index, mount in ipairs(mounts) do
            local controls = {
                ui.button({ controlSize = "sm", text = "Edit", width = 60, variant = "ghost", enabled = not busy and not mount.mounted,
                    tooltip = mount.mounted and "Unmount before editing" or "Edit mount",
                    onClick = function() beginForm("mount", mount) end }),
                ui.button({ controlSize = "sm", glyph = "trash", width = 32, variant = "ghost", enabled = not busy and not mount.mounted,
                    tooltip = mount.mounted and "Unmount before removing" or "Remove mount",
                    onClick = function() askPending("remove-mount", mount) end }),
            }
            addReorderControls(controls, "mounts", mounts, index)
            table.insert(list, ui.row({ gap = 8, align = "center", fill = "surface_container",
                radius = 6, paddingV = 6, paddingH = 8 }, {
                ui.column({ gap = 2, flexGrow = 1 }, {
                    ui.label({ text = mount.label, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                    ui.label({ text = (mount.remote or "") .. " → " .. (mount.path or ""), color = "on_surface_variant", fontSize = 11, maxLines = 1 }),
                }),
                ui.row({ gap = 6, width = 174, justify = "end", align = "center" }, controls),
            }))
        end
        table.insert(list, ui.separator({ orientation = "horizontal" }))
        table.insert(list, ui.label({ text = "Tasks", fontWeight = "bold", color = "primary" }))
        local entries = orderedTransferEntries()
        if #entries == 0 then table.insert(list, ui.label({ text = "No tasks configured.", color = "on_surface_variant" })) end
        for index, entry in ipairs(entries) do
            local item = entry.item
            local controls
            if entry.kind == "task" then
                controls = {
                    ui.button({ controlSize = "sm", text = "Edit", width = 60, variant = "ghost", enabled = not busy and not item.running,
                        tooltip = item.running and "Stop before editing" or "Edit task",
                        onClick = function() beginForm("task", item) end }),
                    ui.button({ controlSize = "sm", glyph = "trash", width = 32, variant = "ghost", enabled = not busy and not item.running,
                        tooltip = item.running and "Stop before removing" or "Remove task",
                        onClick = function() askPending("remove-task", item) end }),
                }
            else
                controls = {
                    ui.button({ controlSize = "sm", text = "Edit", width = 60, variant = "ghost", enabled = not busy and not item.running,
                        tooltip = item.running and "Stop before editing" or "Edit Bisync pair",
                        onClick = function() beginForm("bisync", item) end }),
                    ui.button({ controlSize = "sm", glyph = "trash", width = 32, variant = "ghost", enabled = not busy and not item.running,
                        tooltip = item.running and "Stop before removing" or "Remove Bisync pair",
                        onClick = function() askPending("remove-bisync", item) end }),
                }
            end
            addReorderControls(controls, "tasks", entries, index)
            local title = entry.kind == "task" and (item.name .. " · " .. string.upper(item.action)) or (item.name .. " · BISYNC")
            local detail = entry.kind == "task" and directionLabel(item.direction) or (item.path1 .. " ↔ " .. item.path2)
            table.insert(list, ui.row({ gap = 8, align = "center", fill = "surface_container",
                radius = 6, paddingV = 6, paddingH = 8 }, {
                ui.column({ gap = 2, flexGrow = 1 }, {
                    ui.label({ text = title, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                    ui.label({ text = detail, color = "on_surface_variant", fontSize = 11, maxLines = 1 }),
                }),
                ui.row({ gap = 6, width = 174, justify = "end", align = "center" }, controls),
            }))
        end
        if #pipelines > 0 then table.insert(list, ui.label({ text = "Pipelines", fontWeight = "bold", color = "primary" })) end
        for _, pipeline in ipairs(pipelines) do
            local stepNames = {}
            local choices = pipelineChoices()
            for _, step in ipairs(pipeline.steps or {}) do
                for _, choice in ipairs(choices) do
                    if choice.kind == step.type and choice.id == step.id then table.insert(stepNames, choice.item.name) end
                end
            end
            local detail = #stepNames > 0 and table.concat(stepNames, " → ") or "No steps"
            if pipeline.schedule then
                local when = pipeline.schedule.frequency == "daily" and "Daily" or "Weekly " .. (pipeline.schedule.weekday or "monday")
                detail = detail .. " · " .. when .. " at " .. pipeline.schedule.time
            end
            local controls = {
                ui.button({ controlSize = "sm", text = "Edit", width = 60, variant = "ghost", enabled = not busy and not pipeline.running,
                    onClick = function() beginForm("pipeline", pipeline) end }),
                ui.button({ controlSize = "sm", glyph = "trash", width = 32, variant = "ghost", enabled = not busy and not pipeline.running,
                    onClick = function() askPending("remove-pipeline", pipeline) end }),
            }
            table.insert(list, ui.row({ gap = 8, align = "center", fill = "surface_container", radius = 6, paddingV = 6, paddingH = 8 }, {
                ui.column({ gap = 2, flexGrow = 1 }, {
                    ui.label({ text = pipeline.name, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                    ui.label({ text = detail, color = "on_surface_variant", fontSize = 11, maxLines = 2 }),
                }), table.unpack(controls),
            }))
        end
        table.insert(list, ui.separator({ orientation = "horizontal" }))
        table.insert(list, ui.label({ text = "Diagnostics · logs may contain filenames, paths, and provider errors", color = "on_surface_variant", maxLines = 2 }))
        table.insert(list, ui.row({ gap = 8, align = "center" }, {
            ui.button({ controlSize = "sm", text = loggingEnabled and "Disable logging" or "Enable logging",
                variant = loggingEnabled and "outline" or "secondary", enabled = not busy,
                onClick = function() runBackend("save-diagnostics", noctalia.json.encode({logging = not loggingEnabled})) end }),
            ui.button({ controlSize = "sm", text = "Open logs folder", glyph = "folder-open", variant = "ghost", enabled = not busy,
                onClick = function() runBackend("open-logs") end }),
        }))
        for _, mount in ipairs(mounts) do
            if mount.log then
                table.insert(list, ui.row({ gap = 8, align = "center" }, {
                    ui.label({ text = "Mount · " .. mount.label, flexGrow = 1, maxLines = 1 }),
                    ui.button({ controlSize = "sm", text = "Open log", glyph = "document", variant = "ghost", enabled = not busy,
                        onClick = function() runBackend("open-mount-log", mount.id) end }),
                }))
            end
        end
        for _, task in ipairs(tasks) do
            if task.log then
                table.insert(list, ui.row({ gap = 8, align = "center" }, {
                    ui.label({ text = "Task · " .. task.name, flexGrow = 1, maxLines = 1 }),
                    ui.button({ controlSize = "sm", text = "Open log", glyph = "document", variant = "ghost", enabled = not busy,
                        onClick = function() runBackend("open-task-log", task.id) end }),
                }))
            end
        end
        for _, item in ipairs(bisyncs) do
            if item.log then
                table.insert(list, ui.row({ gap = 8, align = "center" }, {
                    ui.label({ text = "Bisync · " .. item.name, flexGrow = 1, maxLines = 1 }),
                    ui.button({ controlSize = "sm", text = "Open log", glyph = "document", variant = "ghost", enabled = not busy,
                        onClick = function() runBackend("open-bisync-log", item.id) end }),
                }))
            end
        end
        if #mounts == 0 and #tasks == 0 and #bisyncs == 0 then
            table.insert(list, ui.label({ text = "No saved entries or logs yet.", color = "on_surface_variant" }))
        end
        table.insert(list, ui.button({ controlSize = "sm", text = "Data directory setting", glyph = "settings", variant = "ghost",
            onClick = "openSettings" }))
    elseif activeTab == "mounts" then
        table.insert(list, ui.label({ text = "Mount status and live VFS transfer activity", color = "on_surface_variant" }))
        if #mounts == 0 then table.insert(list, ui.label({ text = "No mounts configured. Add one from Settings." })) end
        for index, mount in ipairs(mounts) do
            local uploadState = mount.uploads and mount.uploads.state or "unknown"
            local subtitle = (mount.remote or "") .. " → " .. (mount.path or "") .. "\n" .. mount.status
            if mount.mounted then subtitle = subtitle .. " · uploads " .. uploadState end
            local runtimeLines = {}
            if mount.mounted and mount.stats then
                runtimeLines = progressLines(mount.stats)
            end
            local controls = {}
            if mount.mounted then
                table.insert(controls, ui.button({ controlSize = "sm", text = "Open", glyph = "folder-open", variant = "ghost", enabled = not busy, onClick = function() runBackend("open", mount.id) end }))
                table.insert(controls, ui.button({ controlSize = "sm", text = "Unmount", glyph = "player-stop", variant = "outline", enabled = not busy and uploadState == "clear", tooltip = uploadState == "clear" and "Unmount after two clear upload checks" or "Pending or unknown uploads block unmount", onClick = function() runBackend("unmount", mount.id) end }))
            else
                table.insert(controls, ui.button({ controlSize = "sm", text = "Mount", glyph = "player-play", variant = "secondary", enabled = not busy and mount.status == "Off", onClick = function() runBackend("mount", mount.id) end }))
            end
            table.insert(list, ui.column({ key = "mount-" .. mount.id, gap = 6, paddingV = 8, paddingH = 10,
                fill = "surface_container", radius = 8 }, {
                ui.label({ text = mount.label, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                ui.label({ text = subtitle, color = "on_surface_variant", fontSize = 11, maxLines = 2 }),
                ui.label({ text = table.concat(runtimeLines, "\n"), color = mount.mounted and "primary" or "on_surface_variant", fontSize = 11, maxLines = 5 }),
                ui.row({ gap = 6, align = "center" }, controls),
            }))
        end
    else
        table.insert(list, ui.label({ text = "Task progress, speeds, and recent run status", color = "on_surface_variant" }))
        if #tasks == 0 and #bisyncs == 0 and #pipelines == 0 then table.insert(list, ui.label({ text = "No tasks configured. Add a task from Settings." })) end
        local transferCards = {}
        for index, task in ipairs(tasks) do
            local state = task.running and "Running" or task.status
            local direction = directionLabel(task.direction)
            local subtitle = string.format("%s · %s · %s", string.upper(task.action), direction, state)
            if task.running then subtitle = subtitle .. string.format(" · destination %d/%d", task.destination or 0, task.total or 0) end
            if task.running then
                local lines = progressLines(task.stats)
                if #lines > 0 then subtitle = subtitle .. "\n" .. table.concat(lines, "\n") end
            end
            if task.source then subtitle = subtitle .. "\n" .. task.source .. " → " .. table.concat(task.destinationsList or {}, "; ") end
            if task.schedule then
                local when = task.schedule.frequency == "daily" and "Daily" or "Weekly " .. (task.schedule.weekday or "monday")
                subtitle = subtitle .. "\nScheduled · " .. when .. " at " .. task.schedule.time .. " local time"
            end
            local history = task.history or {}
            if #history > 0 then
                subtitle = subtitle .. "\nLast: " .. (history[1].status or "unknown")
                if history[1].startedAt and history[1].startedAt ~= "" then subtitle = subtitle .. " · " .. string.sub(history[1].startedAt, 1, 16):gsub("T", " ") end
                if #history > 1 then subtitle = subtitle .. " · Before: " .. (history[2].status or "unknown") end
            end
            local controls = {}
            if task.running then
                table.insert(controls, ui.button({ controlSize = "sm", text = "Stop", glyph = "player-stop", variant = "destructive", enabled = not busy, onClick = function() askPending("stop", task) end }))
            else
                table.insert(controls, ui.button({ controlSize = "sm", text = "Run", glyph = "player-play", variant = "secondary", enabled = not busy, onClick = function() askPending("run", task) end }))
                if task.destinations == 1 then
                    table.insert(controls, ui.button({ controlSize = "sm", text = "Reverse", glyph = "arrows-exchange", variant = "ghost", enabled = not busy, onClick = function() askPending("reverse", task) end }))
                end
            end
            transferCards[task.id] = ui.column({ key = "task-" .. task.id, gap = 6, paddingV = 8, paddingH = 10,
                fill = "surface_container", radius = 8 }, {
                ui.label({ text = task.name, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                ui.label({ text = subtitle, color = task.running and "primary" or "on_surface_variant", fontSize = 11, maxLines = 9 }),
                ui.row({ gap = 6, align = "center" }, controls),
            })
        end
        for index, item in ipairs(bisyncs) do
            local state = item.running and "Running" or item.status
            local subtitle = "Path 1: " .. item.path1 .. "\nPath 2: " .. item.path2
            if item.schedule then
                local when = item.schedule.frequency == "daily" and "Daily" or "Weekly " .. (item.schedule.weekday or "monday")
                subtitle = subtitle .. "\nScheduled · " .. when .. " at " .. item.schedule.time .. " local time"
            end
            if item.running then
                subtitle = subtitle .. "\n" .. table.concat(progressLines(item.stats), "\n")
            end
            local history = item.history or {}
            if #history > 0 then
                subtitle = subtitle .. "\nLast: " .. (history[1].status or "unknown")
                if history[1].startedAt and history[1].startedAt ~= "" then subtitle = subtitle .. " · " .. string.sub(history[1].startedAt, 1, 16):gsub("T", " ") end
                if #history > 1 then subtitle = subtitle .. " · Before: " .. (history[2].status or "unknown") end
            else
                subtitle = subtitle .. "\nResync preference: " .. (item.resyncMode or "path1")
            end
            local controls = {}
            if item.running then
                table.insert(controls, ui.button({ controlSize = "sm", text = "Stop", glyph = "player-stop", variant = "destructive", enabled = not busy,
                    onClick = function() askPending("stop-bisync", item) end }))
            else
                table.insert(controls, ui.button({ controlSize = "sm", text = "Run", glyph = "player-play", variant = "secondary", enabled = not busy,
                    onClick = function() askPending("run-bisync", item) end }))
                table.insert(controls, ui.button({ controlSize = "sm", text = "Resync", variant = "outline", enabled = not busy,
                    onClick = function() askPending("resync-bisync", item) end }))
            end
            transferCards[item.id] = ui.column({ key = "bisync-" .. item.id, gap = 6, paddingV = 8, paddingH = 10,
                fill = "surface_container", radius = 8 }, {
                ui.label({ text = item.name .. " · BISYNC · " .. state, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                ui.label({ text = subtitle, color = item.running and "primary" or "on_surface_variant", fontSize = 11, maxLines = 9 }),
                ui.row({ gap = 6, align = "center" }, controls),
            })
        end
        for _, entry in ipairs(orderedTransferEntries()) do
            local card = transferCards[entry.id]
            if card then table.insert(list, card) end
        end
        if #pipelines > 0 then table.insert(list, ui.label({ text = "Pipelines", fontWeight = "bold" })) end
        for _, pipeline in ipairs(pipelines) do
            local subtitle = string.format("%s · %d/%d steps", pipeline.running and "Running" or (pipeline.status or "Ready"),
                pipeline.step or 0, pipeline.total or #(pipeline.steps or {}))
            if pipeline.currentStepName then subtitle = subtitle .. "\nCurrent step · " .. pipeline.currentStepName end
            if pipeline.failure then subtitle = subtitle .. "\n" .. pipeline.failure end
            if pipeline.schedule then
                local when = pipeline.schedule.frequency == "daily" and "Daily" or "Weekly " .. (pipeline.schedule.weekday or "monday")
                subtitle = subtitle .. "\nScheduled · " .. when .. " at " .. pipeline.schedule.time .. " local time"
            end
            local controls = {}
            if pipeline.running then
                table.insert(controls, ui.button({ controlSize = "sm", text = "Stop", glyph = "player-stop", variant = "destructive", enabled = not busy,
                    onClick = function() askPending("stop-pipeline", pipeline) end }))
            else
                table.insert(controls, ui.button({ controlSize = "sm", text = "Run", glyph = "player-play", variant = "secondary", enabled = not busy,
                    onClick = function() askPending("run-pipeline", pipeline) end }))
            end
            table.insert(list, ui.column({ key = "pipeline-" .. pipeline.id, gap = 6, paddingV = 8, paddingH = 10,
                fill = "surface_container", radius = 8 }, {
                ui.label({ text = pipeline.name, fontWeight = "bold", fontSize = 13, maxLines = 1 }),
                ui.label({ text = subtitle, color = pipeline.running and "primary" or "on_surface_variant", fontSize = 11, maxLines = 5 }),
                ui.row({ gap = 6, align = "center" }, controls),
            }))
        end
    end

    local content = {
        ui.row({ align = "center", justify = "space_between" }, head),
    }
    if activeTab ~= "settings" then table.insert(content, ui.row({ gap = 6 }, tabs)) end
    if #addActions > 0 then
        table.insert(content, ui.row({ gap = 6, justify = "end" }, addActions))
    end
    table.insert(content, ui.scroll({ flexGrow = 1, gap = 8 }, list))
    panel.render(ui.column({ gap = 8, padding = 12, flexGrow = 1 }, content))
end

function openSettings()
    noctalia.openSettings()
end

function onOpen()
    local tabState = loadTabState()
    activeTab, returnTab = tabState.activeTab, tabState.returnTab
    form, pending = nil, nil
    loadSnapshot("Loading Rclone status…")
end

function update()
    if not busy and not form and not pending then
        loadSnapshot("Auto-refreshed")
    end
end
