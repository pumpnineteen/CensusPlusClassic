local MAJOR, MINOR = "LibChunkedProcessor-1.0", 1
local lib = LibStub:NewLibrary(MAJOR, MINOR)
if not lib then return end

lib.DEFAULT_CHUNK_SIZE = 100

local C_Timer = C_Timer
local type    = type
local pairs   = pairs
local assert  = assert

lib.processes = lib.processes or {}

function lib:BuildFlattenIterator(levels, withPath, keyFilterFunction, keyFilterList)
    assert(type(levels) == "number" and levels >= 0,
        "flatten_levels must be an integer >= 0")
    assert(type(withPath) == "boolean",
        "with_path must be a boolean")
    if keyFilterFunction then
        assert(type(keyFilterFunction) == "function", "keyFilterFunction must be a function or nil")
    end
    if keyFilterList then
        assert(type(keyFilterList) == "table", "keyFilterList must be a table or nil")
    end

    -- copy the current path so each yield gets its own list
    local function copyPath(path)
        if not withPath then return nil end
        local p = {}
        for i = 1, #path do p[i] = path[i] end
        return p
    end

    local descend

    local function appendKey(path, key)
        local childPath = {}
        for i = 1, #path do
            childPath[i] = path[i]
        end
        childPath[#childPath + 1] = key
        return childPath
    end


    local function processValue(v, childDepth, path, k)
        local childPath = appendKey(path, k)

        if type(v) == "table" then
            if childDepth == levels then
                coroutine.yield(v, withPath and childPath or nil)         
            else
                descend(v, childDepth, childPath)   
            end
        else
            -- non-table leaf
            if levels == 0 then
                coroutine.yield(v, withPath and childPath or nil)          
            end
            -- for levels>0: non-table before depth N is skipped
        end
    end

    -- descend(node, depth, path): node's direct children are at depth+1.
    -- `path` holds the keys of node's ancestors (root keys so far).
    descend = function(node, depth, path)
        local childDepth = depth + 1
        local childKey = keyFilterList and keyFilterList[childDepth]
        if childKey then
            local v = node[childKey]
            if v ~= nil then
                processValue(v, childDepth, path, childKey)
            end
        else 
            for k, v in pairs(node) do
                if not keyFilterFunction then
                    processValue(v, childDepth, path, k)
                else
                    local childPath
                    if withPath then
                        childPath = copyPath(path)
                        if childPath then childPath[#childPath + 1] = k end
                    else
                        -- withPath is false but keyFilter still needs the child key;
                        -- build a throwaway path just for the filter call.
                        childPath = {}
                        for i = 1, #path do childPath[i] = path[i] end
                        childPath[#childPath + 1] = k
                    end
                    if keyFilterFunction(childPath) then
                        processValue(v, childDepth, path, k)
                    end
                end
            end
        end
    end

    return function(t)
        local co = coroutine.wrap(function()
            descend(t, 0, {})   -- root's children are at depth 1
        end)
        return co, nil, nil
    end
end

function lib:ProcessLargeTable(t, config)
    assert(type(t) == "table",              "ProcessLargeTable: t must be a table")
    assert(type(config) == "table",         "ProcessLargeTable: config must be a table")
    assert(type(config.computation) == "function", "ProcessLargeTable: config.computation must be a function")

    local computation = config.computation
    local chunkSize   = config.chunkSize or lib.DEFAULT_CHUNK_SIZE
    local onDone      = config.onDone  -- optional, function(job)

    local job = {}
    job.status = "idle"

    local resolveIterator = config.iterator
    if config.flatten_levels ~= nil then
        resolveIterator = self:BuildFlattenIterator(
            config.flatten_levels, config.with_path, config.keyFilterFunction, config.keyFilterList)
    end

    local iter, state, initial = resolveIterator and resolveIterator(t) or pairs(t)

    local co = coroutine.create(function()
        local count = 0
        for k, v in iter, state, initial do
            computation(k, v)
            count = count + 1
            if count % chunkSize == 0 then
                coroutine.yield()
            end
        end
    end)

    local function _cleanup()
        if config.processName then
            lib.processes[config.processName] = nil
        end
    end

    local function step()
        if job.status ~= "running" then return end  -- paused or cancelled, stop ticking

        local ok, err = coroutine.resume(co)
        if not ok then
            job.status = "cancelled"
            _cleanup()
            error("ProcessLargeTable coroutine error: " .. tostring(err))
        end

        if coroutine.status(co) == "dead" then
            job.status = "completed"
            _cleanup()
            if onDone then onDone(job) end
        else
            C_Timer.After(0, step)
        end
    end

    function job:start()
        if self.status ~= "idle" then
            print("|cffff9900Warning:|r ProcessLargeTable job:start() called on a non-idle job (status: " .. self.status .. ")")
            return
        end
        self.status = "running"
        step()
    end

    function job:pause()
        if self.status ~= "running" then
            print("|cffff9900Warning:|r ProcessLargeTable job:pause() called on a non-running job (status: " .. self.status .. ")")
            return
        end
        self.status = "paused"
        -- step() will naturally stop ticking since it checks status at the top
    end

    function job:resume()
        if self.status ~= "paused" then
            print("|cffff9900Warning:|r ProcessLargeTable job:resume() called on a non-paused job (status: " .. self.status .. ")")
            return
        end
        self.status = "running"
        step()  -- re-enter the tick loop
    end

    function job:cancel()
        if self.status ~= "running" and self.status ~= "paused" then
            print("|cffff9900Warning:|r ProcessLargeTable job:cancel() called on a non-active job (status: " .. self.status .. ")")
            return
        end
        self.status = "cancelled"
        _cleanup()
        if onDone then onDone(self) end
    end

    if config.processName then
        if lib.processes[config.processName] then
            print("|cffff9900Warning:|r ProcessLargeTable job with name '" .. config.processName .. "' already exists!")
            return nil
        end
        lib.processes[config.processName] = job
    end

    return job
end

function lib:GetProcess(processName)
    return lib.processes[processName]
end

function lib:CancelProcess(processName)
    local job = lib.processes[processName]
    if job then
        job:cancel()
    end
end

function lib:PauseProcess(processName)
    local job = lib.processes[processName]
    if job then
        job:pause()
    end
end

function lib:ResumeProcess(processName)
    local job = lib.processes[processName]
    if job then
        job:resume()
    end
end


-- Usage example (flat table):
--
-- local job = lib:ProcessLargeTable(MyAddon.myTable, {
--     processName = "myJob",
--     chunkSize   = 200,
--     computation = function(k, v)
--         -- your work here
--     end,
--     onDone = function(job)
--         if job.status == "completed" then
--             print("Done!")
--         elseif job.status == "cancelled" then
--             print("Cancelled.")
--         end
--     end,
-- })
-- job:start()


-- Usage example (deep table: realm->faction->race->class->name):
--
-- local function deepIterator(t)
--     local co = coroutine.wrap(function()
--         for realm, factions in pairs(t) do
--             for faction, races in pairs(factions) do
--                 for race, classes in pairs(races) do
--                     for class, names in pairs(classes) do
--                         for name, data in pairs(names) do
--                             coroutine.yield(name, data)
--                         end
--                     end
--                 end
--             end
--         end
--     end)
--     return co, nil, nil
-- end
--
-- local job = lib:ProcessLargeTable(MyAddon.myDeepTable, {
--     processName = "deepJob",
--     iterator    = deepIterator,
--     computation = function(name, data)
--         -- your work here
--     end,
--     onDone = function(job)
--         print("Status: " .. job.status)
--     end,
-- })
-- job:start()