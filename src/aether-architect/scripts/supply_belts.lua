-- Join compatible item inputs while keeping their approaches open.
local supply_belts = {}
local east, south, north = defines.direction.east, defines.direction.south, defines.direction.north

local key = require("scripts.protos").tile_key

local function spec(name, x, y, direction, underground)
  return {name=name, position={x, y}, direction=direction, type=underground}
end

local function same_edges(actual, expected)
  if #actual ~= #expected then return false end
  for _, entity in ipairs(actual) do
    local found = false
    for _, other in ipairs(expected) do
      if entity == other then found = true; break end
    end
    if not found then return false end
  end
  return true
end

-- Use the existing west belt tails to make room for a full-width splitter.
-- The turn on each end of the branch preserves both belt lanes.
local function fit(surface, force, belt, protected, upstream, downstream, x, created)
  local a, b = upstream.y, downstream.y
  local step = b > a and 1 or -1
  local direction = step == 1 and south or north
  local first, last = a + step, b - step
  local removed, old = {}, {}
  local function at(px, py)
    return surface.find_entity(belt.belt, {px+0.5, py+0.5})
  end
  local lead, direct, receiving = at(x-2,a), at(x,a), at(x+1,b)
  if not (lead and direct and receiving) then return end
  local function remove(px, py, previous, following)
    local entity = at(px, py)
    if not entity or entity.direction ~= east or protected[key(px,py)] then return false end
    local edges = entity.belt_neighbours
    if not same_edges(edges.inputs, previous and {previous} or {})
      or not same_edges(edges.outputs, {following}) then return false end
    removed[#removed+1] = entity
    old[#old+1] = spec(belt.belt, px+0.5, py+0.5, east)
    return true
  end
  if not remove(x-1,a,lead,direct) then return end
  for px = downstream.x, x do
    if not remove(px,b,px > downstream.x and at(px-1,b) or nil,at(px+1,b)) then return end
  end
  local function free(name, px, py)
    return not protected[key(px,py)] and surface.can_place_entity{
      name=name, position={px+0.5,py+0.5}, direction=direction, force=force}
  end
  if not free(belt.belt,x-1,first) or not free(belt.belt,x,first) then return end
  -- Shortest straight run by entity count, with underground crossings.
  local best = {[b]={cost=0}}
  for y = last, first, -step do
    local next_node = best[y+step]
    if next_node and free(belt.belt,x,y) then best[y] = {cost=next_node.cost+1, next=y+step} end
    if y ~= first and free(belt.underground,x,y) then
      for span = 2, belt.max_span do
        local exit = y+step*span
        if (b-exit)*step < 1 then break end
        local mouth = surface.find_entity(belt.underground,{x+0.5,exit-step+0.5})
        if mouth and mouth.direction == direction then break end
        local after = best[exit+step]
        if after and (not best[y] or after.cost+2 < best[y].cost)
          and free(belt.underground,x,exit) then
          best[y] = {cost=after.cost+2, next=exit+step, exit=exit}
        end
      end
    end
  end
  -- One display also disappears. Keep the edit only if the total does not grow.
  if not best[first] or best[first].cost+2 > #removed+1 then return end
  local replacements = {spec(belt.splitter,x-0.5,a+0.5+step/2,east)}
  local y = first
  while y ~= b do
    local node = best[y]
    if node.exit then
      replacements[#replacements+1] = spec(belt.underground,x+0.5,y+0.5,direction,"input")
      replacements[#replacements+1] = spec(belt.underground,x+0.5,node.exit+0.5,direction,"output")
    else
      replacements[#replacements+1] = spec(belt.belt,x+0.5,y+0.5,direction)
    end
    y = node.next
  end
  replacements[#replacements+1] = spec(belt.belt,x+0.5,b+0.5,east)

  local function place(parameters)
    parameters.force = force
    local entity = surface.create_entity(parameters)
    if entity and created then created[#created+1] = entity end
    return entity
  end
  for _, entity in ipairs(removed) do entity.destroy() end
  local added = {}
  for _, parameters in ipairs(replacements) do
    local entity = place(parameters)
    if not entity then break end
    added[#added+1] = entity
  end
  local valid = #added == #replacements
  if valid then
    for i, entity in ipairs(added) do
      local edges = entity.belt_neighbours
      local inputs = {added[i-1] or lead}
      local outputs = {added[i+1] or receiving}
      if i == 1 then outputs[2] = direct end
      local mouth = replacements[i].type
      if mouth then
        local peer = mouth == "input" and outputs[1] or inputs[1]
        if entity.underground_belt_neighbour ~= peer then valid = false; break end
        local physical = mouth == "input" and edges.outputs or edges.inputs
        if #physical > 0 and not same_edges(physical,{peer}) then valid = false; break end
        if mouth == "input" then outputs = physical else inputs = physical end
      end
      if not same_edges(edges.inputs,inputs) or not same_edges(edges.outputs,outputs) then
        valid = false; break
      end
    end
  end
  if not valid then
    for _, entity in ipairs(added) do entity.destroy() end
    for _, parameters in ipairs(old) do assert(place(parameters), "Cannot restore external belt tail") end
    return
  end
  return #added-#removed
end

local function start_join(surface, force, plan)
  local groups, order, protected = {}, {}, {}
  local function protect(port, direction)
    for distance = 1, 2 do
      for _, v in ipairs(direction) do
        protected[key(port.x+v[1]*distance,port.y+v[2]*distance)] = true
      end
    end
  end
  local outward = {[east]={{-1,0}}, [south]={{0,-1}}, [north]={{0,1}},
    [defines.direction.west]={{1,0}}}
  for _, port in ipairs(plan.supply_ports) do
    protect(port,outward[port.direction])
    if port.tail and port.rate > 0 and prototypes.item[port.name].get_spoil_ticks() == 0 then
      if not groups[port.name] then
        groups[port.name] = {}; order[#order+1] = port.name
      end
      table.insert(groups[port.name],port)
    end
  end
  local pairs_exist = false
  for _, name in ipairs(order) do
    local ports = groups[name]
    if #ports > 1 then
      pairs_exist = true
      table.sort(ports,function(a,b) return a.y < b.y end)
    end
  end
  if not pairs_exist then return end
  for _, port in ipairs(plan.waste_ports or {}) do protect(port,outward[port.direction]) end
  for _, port in ipairs(plan.item_exports or {}) do protect(port,outward[port.direction]) end
  for _, port in ipairs(plan.fluid_exports or {}) do protect(port,outward[south]) end
  return {groups=groups, order=order, protected=protected, joined={}, group=1, index=1,
    arms=surface.find_entities_filtered{type="inserter",force=force}, arm=1}
end

-- Keep a pair atomic. fit either validates the replacement or puts its
-- original belts back before the job may be saved or cancelled.
function supply_belts.join(surface, force, plan, belt, created, progress)
  if not belt or not belt.shared_supply or plan.heat then return true end
  local state = progress and progress.join or start_join(surface,force,plan)
  if not state then return true end
  if progress then progress.join=state end
  local protected=state.protected
  -- A new belt must not become an unintended pickup or drop.
  local last = progress and math.min(#state.arms,state.arm+511) or #state.arms
  for i=state.arm,last do
    local entity=state.arms[i]
    for _, p in ipairs({entity.pickup_position,entity.drop_position}) do
      protected[key(math.floor(p.x),math.floor(p.y))] = true
    end
  end
  state.arm=last+1
  if last<#state.arms then return false end
  local remaining=progress and 6 or math.huge
  for g=state.group,#state.order do
    local ports=state.groups[state.order[g]]
    local i=state.index
    while i < #ports do
      if remaining<=0 then
        state.group,state.index=g,i
        return false
      end
      local a, b = ports[i], ports[i+1]
      local change
      -- shortcut: pair nearby rows in the existing margin; longer shared
      -- trunks compete with the factory routers for space.
      if a.x == b.x and b.y-a.y >= 3 and b.y-a.y <= 2*belt.max_span+6
        and a.rate+b.rate <= belt.items_per_sec*0.9 then
        remaining=remaining-1
        for x = math.min(a.tail,b.tail), a.x+2, -1 do
          change = fit(surface,force,belt,protected,a,b,x,created)
          if not change then
            change = fit(surface,force,belt,protected,b,a,x,created)
            if change then a,b = b,a end
          end
          if change then break end
        end
      end
      if change then
        a.rate = a.rate+b.rate
        state.joined[#state.joined+1] = b
        plan.placed = plan.placed+change
        i = i+1
      end
      i = i+1
    end
    state.index=1
  end
  local joined = {}
  for _,port in ipairs(state.joined) do joined[port]=true end
  local n = 0
  for _, port in ipairs(plan.supply_ports) do
    if not joined[port] then n = n+1; plan.supply_ports[n] = port end
  end
  for i = n+1, #plan.supply_ports do plan.supply_ports[i] = nil end
  if progress then progress.join=nil end
  return true
end

return supply_belts
