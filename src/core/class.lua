-- Minimal class & property system for Basalt.

local require = ...
local reactive = require("core/reactive")
local state = require("core/state")
local layout = require("core/layout")

--- A minimal class system with property support.
---@class Class
local class = {}
local unpack = table.unpack or unpack
local floor = math.floor

local function syncMirroredState(t, prop, value)
    if prop.state and t.setState then
        local active = prop.stateWhen and prop.stateWhen(value, t) or not not value
        t:setState(prop.state, active)
    end
end

local function isDynamic(prop, value)
    local kind = type(value)
    if kind == "function" then return not prop.rawFunction end
    return kind == "table" and state.is(value)
end

local geometryKinds = {
    position = "a number or a dynamic value",
    size = "a number, basalt.auto(), basalt.fill(), basalt.percent() or a dynamic value",
    limit = "a number, false or a dynamic value",
}

local function describeValue(value)
    if type(value) == "string" then return ("%q"):format(value) end
    if layout.is(value) then return "a layout value" end
    if type(value) == "table" then return "a table" end
    return tostring(value)
end

--- Rounds to whole cells; nil for NaN and infinity, which are no position.
local function wholeCells(value)
    local cells = floor(value + 0.5)
    if cells ~= cells or cells == math.huge or cells == -math.huge then return nil end
    return cells
end

--- Turns an assigned geometry value into whole terminal cells, or raises an
--- error naming the property. Dynamic values pass through unresolved.
local function assignedCells(t, k, prop, value)
    local kind = type(value)
    if isDynamic(prop, value) then return value end
    local geometry = prop.geometry
    if geometry == "size" and layout.is(value) then return value end
    if geometry == "limit" and value == false then return value end
    local number = (kind == "number" and value) or (kind == "string" and tonumber(value))
    local cells = number and wholeCells(number)
    if cells then return cells end
    error("Basalt: " .. state.describe(t, k) .. " must be " .. geometryKinds[geometry]
        .. ", got " .. describeValue(value), 3)
end

--- Turns the result of a dynamic geometry value into whole terminal cells.
local function resolvedCells(t, k, geometry, value)
    if type(value) == "number" then
        if value % 1 == 0 then return value end
        local cells = wholeCells(value)
        if cells then return cells end
    elseif geometry == "size" and layout.is(value) then
        return value
    elseif geometry == "limit" and not value then
        return value
    end
    error("Basalt: the dynamic value of " .. state.describe(t, k) .. " returned "
        .. describeValue(value) .. ", expected a number", 0)
end

-- Change tracking for dynamic values of properties with an onChange hook.
-- `_tracked` lists those property names and maps each name to a record:
--   last    the value the dynamic source resolved to most recently
--   shaped  the value the hook stored in its place (e.g. a clamped number)
--   touched the source was changed in place since the last resolution
local function trackingRecord(t, k, create)
    local tracked = rawget(t, "_tracked")
    if not tracked then
        if not create then return nil end
        tracked = {}
        rawset(t, "_tracked", tracked)
    end
    local record = tracked[k]
    if not record and create then
        record = {}
        tracked[k] = record
        tracked[#tracked + 1] = k
    end
    return record
end

local function stopTracking(t, k)
    local tracked = rawget(t, "_tracked")
    if not tracked or not tracked[k] then return end
    tracked[k] = nil
    for i = #tracked, 1, -1 do
        if tracked[i] == k then table.remove(tracked, i) end
    end
end

--- Runs the onChange hook when a dynamic value resolves to something new and
--- returns the value the element should see.
local function notifyResolved(t, k, prop, value)
    local record = trackingRecord(t, k)
    if not record then return value end
    if record.last ~= value or (record.touched and type(value) == "table") then
        local last, shaped, touched = record.last, record.shaped, record.touched
        local old = shaped
        if old == nil then old = last end
        -- Stored first, so a hook reading its own property does not recurse.
        record.last, record.shaped, record.touched = value, nil, nil
        local p = rawget(t, "_p")
        local source = rawget(p, k)
        local ok, err = pcall(prop.onChange, t, value, old)
        if not ok then
            -- The element never took the value over: report it on every
            -- read instead of only on the first one.
            record.last, record.shaped, record.touched = last, shaped, touched
            error(err, 0)
        end
        local stored = rawget(p, k)
        if stored ~= source then
            -- The hook normalized the value by storing it. Keep that result
            -- for reads, but leave the dynamic source in place.
            p[k] = source
            if not trackingRecord(t, k) then
                local tracked = rawget(t, "_tracked")
                tracked[k] = record
                tracked[#tracked + 1] = k
            end
            record.shaped = stored
        end
    else
        record.touched = nil
    end
    local shaped = record.shaped
    if shaped ~= nil then return shaped end
    return value
end

--- Resolves a function, state or other non-plain property value.
--- `authored` is true for the element's own value, false for state styles.
local function resolveSpecValue(t, k, prop, value, authored)
    local dynamic = false
    if type(value) == "function" then
        if not prop.rawFunction then
            value, dynamic = state.resolve(t, k, value, t), true
        end
    elseif state.is(value) then
        if state.isWritable(value) then
            value = state.read(value, t)
        else
            -- A computed value runs a function, which may read this very
            -- property again: resolve it under the same cycle guard.
            value = state.resolve(t, k, state.read, value, t)
        end
        dynamic = true
    end
    if dynamic then
        local geometry = prop.geometry
        if geometry then value = resolvedCells(t, k, geometry, value) end
        if authored and prop.onChange then value = notifyResolved(t, k, prop, value) end
    end
    if prop.state then syncMirroredState(t, prop, value) end
    return value
end

state.onTouch = function(t)
    local tracked = rawget(t, "_tracked")
    if not tracked then return end
    for i = 1, #tracked do
        local record = tracked[tracked[i]]
        if record then record.touched = true end
    end
end

--- Resolves the dynamic values of all properties with an onChange hook, so
--- the hook also runs for properties nothing else reads during a frame.
---@param t Element Element to bring up to date
function class.settle(t)
    local tracked = rawget(t, "_tracked")
    if not tracked then return end
    -- Backwards: a hook may end the tracking of its own property, which
    -- removes that entry and moves the later ones down.
    for i = #tracked, 1, -1 do
        local k = tracked[i]
        if k then local _ = t[k] end
    end
end

local function capitalize(s)
    return s:sub(1, 1):upper() .. s:sub(2)
end

--- Creates a new Basalt class deriving from an optional parent class.
---@param name string Class name
---@param parent? table Parent class
---@return table class
function class.create(name, parent)
    local c = {}
    c.__name = name
    c.__parent = parent
    c.__props = setmetatable({}, parent and { __index = parent.__props } or nil)
    c.__defaults = setmetatable({}, parent and { __index = parent.__defaults } or nil)
    c.__stateStyles = {}
    c.__pmeta = { __index = c.__defaults }

    if parent then setmetatable(c, { __index = parent }) end

    c.__getPropertySpec = function(t, k)
        local prop = c.__props[k]
        if not prop then return false end
        if prop.styleable then
            local resolver = c.__stateResolver
            if resolver then
                -- The cached list is empty for an element without an active
                -- state, which is the common case: skip the lookup then.
                local active = rawget(t, "_activeStates")
                if not active or active[1] then
                    local found, stateValue = resolver(t, k, c)
                    if found then
                        local value = resolveSpecValue(t, k, prop, stateValue, false)
                        if prop.geometry and type(value) == "number" and value % 1 ~= 0 then
                            value = floor(value + 0.5)
                        end
                        return true, value, prop
                    end
                end
            end
        end
        local value = rawget(t, "_p")[k]
        if value == nil then return false end
        local kind = type(value)
        if kind ~= "table" and kind ~= "function" then
            -- Plain values need no resolution; this is the hot path.
            if prop.state then syncMirroredState(t, prop, value) end
            return true, value, prop
        end
        return true, resolveSpecValue(t, k, prop, value, true), prop
    end

    c.__meta = {
        __index = function(t, k)
            local box = rawget(t, "_layoutBox")
            if box and box[k] ~= nil then return box[k] end
            local found, value = c.__getPropertySpec(t, k)
            if found then
                if type(value) == "table" and layout.is(value) then
                    ---@cast value LayoutValue
                    return layout.resolveToken(value, t, k)
                end
                return value
            end
            return c[k]
        end,
        __newindex = function(t, k, v)
            local prop = c.__props[k]
            if not prop then
                rawset(t, k, v)
                return
            end
            if type(v) == "string" and not prop.rawString
                and v:sub(1, 1) == "{" and v:sub(-1) == "}" then
                v = reactive.compile(v, t)
            end
            if prop.geometry and v ~= nil then v = assignedCells(t, k, prop, v) end
            local p = rawget(t, "_p")
            local old = p[k]
            if old == v then return end
            p[k] = v
            if v == nil then v = p[k] end -- nil restores the class default
            local dynamic = isDynamic(prop, v)
            if prop.onChange then
                if dynamic then
                    -- The hook runs once the value resolves to something the
                    -- element has not seen yet (see notifyResolved).
                    local record = trackingRecord(t, k, true)
                    if not isDynamic(prop, old) then
                        record.last, record.shaped, record.touched = old, nil, nil
                    end
                else
                    local record = trackingRecord(t, k)
                    if record then
                        -- Compare against what the dynamic value resolved to.
                        old = record.shaped
                        if old == nil then old = record.last end
                        stopTracking(t, k)
                    end
                    if old ~= v then prop.onChange(t, v, old) end
                end
            end
            if not dynamic then syncMirroredState(t, prop, v) end
            if prop.visual then
                if t.invalidateLayout then t:invalidateLayout(k) end
                if t.markRenderDirty then
                    t:markRenderDirty()
                else
                    t:markDirty()
                end
            end
        end,
        __tostring = function(t)
            return name
        end,
    }

    c.new = function(props)
        local self = setmetatable({
            _p = setmetatable({}, c.__pmeta),
            _handlers = {},
            _class = c,
        }, c.__meta)
        self:setup()
        if props then self:apply(props) end
        return self
    end

    return c
end

--- Defines a property on a class and generates :setX()/:getX() accessors.
--- opts.visual (default true): marks the UI dirty when the value changes.
--- opts.onChange(self, new, old): runs after the value is stored. For a
--- dynamic value it runs whenever that value resolves to something new.
--- opts.rawFunction: functions are stored as-is instead of being treated
--- as dynamic values.
--- opts.rawString: "{...}" strings are stored as-is instead of being
--- compiled as reactive expressions (for user-entered text).
--- opts.state: mirrors the property's truthiness to a named element state.
--- opts.stateWhen(value, self): custom predicate for the mirrored state.
--- opts.styleable=false: state styles cannot override this property.
--- opts.geometry: "position", "size" or "limit". The value is measured in
--- terminal cells: numbers are rounded to whole cells, anything that is not
--- a number is rejected. "size" also accepts layout values, "limit" also
--- accepts false. A class that redefines the property inherits this option.
---@param c table Target class
---@param propName string Property name
---@param default any Shared default value
---@param opts? table Property behavior options
function class.property(c, propName, default, opts)
    opts = opts or {}
    local geometry = opts.geometry
    if geometry == nil then
        local inherited = c.__props[propName]
        geometry = inherited and inherited.geometry
    elseif not geometryKinds[geometry] then
        error("Basalt class: unknown geometry kind '" .. tostring(geometry) .. "'", 2)
    end
    c.__props[propName] = {
        visual = opts.visual ~= false,
        onChange = opts.onChange,
        rawFunction = opts.rawFunction,
        rawString = opts.rawString,
        state = opts.state,
        stateWhen = opts.stateWhen,
        styleable = opts.styleable ~= false,
        geometry = geometry or nil,
    }
    c.__defaults[propName] = default

    local cap = capitalize(propName)
    c["set" .. cap] = function(self, v)
        self[propName] = v
        return self
    end
    c["get" .. cap] = function(self)
        return self[propName]
    end
end

--- Defines a fluent setter plus effective/raw getters spanning multiple
--- existing properties. The combination stores no value of its own.
---
--- class.combinedProperty(Element, "Position", { "x", "y" }) creates:
---   element:setPosition(x, y)
---   element:getPosition()       -- effective/resolved values
---   element:getRawPosition()    -- authored/default values
---@param c table Target class
---@param combinedName string Public combined-property name
---@param propertyNames string[] Ordered component property names
function class.combinedProperty(c, combinedName, propertyNames)
    if type(combinedName) ~= "string" or combinedName == "" then
        error("Basalt class: combined property name must be a non-empty string", 2)
    end
    if type(propertyNames) ~= "table" or #propertyNames == 0 then
        error("Basalt class: combined property list must not be empty", 2)
    end

    local names = {}
    for i = 1, #propertyNames do
        local propName = propertyNames[i]
        if type(propName) ~= "string" or c.__props[propName] == nil then
            error("Basalt class: unknown property '" .. tostring(propName)
                .. "' in combined property " .. combinedName, 2)
        end
        names[i] = propName
    end

    local setterName = "set" .. combinedName
    local getterName = "get" .. combinedName
    local rawGetterName = "getRaw" .. combinedName

    c[setterName] = function(self, ...)
        local values = table.pack(...)
        if values.n ~= #names then
            error("Basalt: " .. setterName .. " expects " .. #names
                .. " values, got " .. values.n, 2)
        end
        for i = 1, #names do self[names[i]] = values[i] end
        return self
    end

    c[getterName] = function(self)
        local values = { n = #names }
        for i = 1, #names do values[i] = self[names[i]] end
        return unpack(values, 1, values.n)
    end

    c[rawGetterName] = function(self)
        local values = { n = #names }
        for i = 1, #names do values[i] = self:raw(names[i]) end
        return unpack(values, 1, values.n)
    end
end

--- Declares an event on a class and generates its :onX(fn) registrar.
---@param c table Target class
---@param eventName string Event name
function class.event(c, eventName)
    c["on" .. capitalize(eventName)] = function(self, fn)
        return self:on(eventName, fn)
    end
end

return class
