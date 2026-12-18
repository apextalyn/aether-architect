-- External belt and pipe connections, displays and blueprint tags.
local supply = {}
local supply_belts = require("scripts.supply_belts")
local vectors = {
  {dx=1,dy=0,direction=defines.direction.west},
  {dx=-1,dy=0,direction=defines.direction.east},
  {dx=0,dy=1,direction=defines.direction.north},
  {dx=0,dy=-1,direction=defines.direction.south},
}

function supply.decorate(args, bs, surface)
  local plan, area = bs.plan, bs.area
  local blocked = {}
  local function key(x,y) return x .. ":" .. y end
  for _, cell in ipairs(plan.blocked) do blocked[key(cell.x,cell.y)] = true end
  local function block(x,y)
    blocked[key(x,y)] = true
    plan.blocked[#plan.blocked+1] = {x=x,y=y}
  end
  local function inside(x,y)
    return x>=area.left_top.x and x<area.right_bottom.x
      and y>=area.left_top.y and y<area.right_bottom.y
  end
  local fluid_cells={}
  local function clear_fluid(x,y,port)
    if blocked[key(x,y)] or not surface.can_place_entity{name="pipe",position={x+0.5,y+0.5},force=args.force} then return false end
    for _,v in ipairs(vectors) do
      local nx,ny=x+v.dx,y+v.dy
      if fluid_cells[key(nx,ny)] and fluid_cells[key(nx,ny)]~=port.name then return false end
      if nx~=port.x or ny~=port.y then
        for _,e in pairs(surface.find_entities_filtered{position={nx+0.5,ny+0.5},type={"pipe","pipe-to-ground"}}) do
          if e.type=="pipe" then return false end
          for _,facing in ipairs(vectors) do
            if facing.direction==e.direction and nx-facing.dx==x and ny-facing.dy==y then return false end
          end
        end
      end
    end
    return true
  end
  local function reserve_fluid(x,y,name)
    fluid_cells[key(x,y)]=name;block(x,y)
    for _,v in ipairs(vectors)do block(x+v.dx,y+v.dy)end
  end
  for _,port in ipairs(plan.fluid_exports or {})do
    reserve_fluid(port.x,port.y-1,port.fluid)
    reserve_fluid(port.x,port.y-2,port.fluid)
  end
  -- Keep the player-side continuations free even when a fluid connector expands the bbox.
  for _,port in ipairs(plan.supply_ports)do
    if port.type=="item"then
      for _,v in ipairs(vectors)do if v.direction==port.direction then
        block(port.x+v.dx,port.y+v.dy);block(port.x+2*v.dx,port.y+2*v.dy)
      end end
    end
  end
  local function matches_connection(entity, target, kind)
    if not entity then return false end
    for _,c in ipairs(entity.get_fluid_box_pipe_connections(1)) do
      if c.target == target and c.connection_type == kind then return true end
    end
    return false
  end

  -- A buried port can stay inside the factory when it retains the only
  -- original connection and has a separate, verified underground partner.
  local function inward_consumer(old, port, v)
    local target
    for _,c in ipairs(old.get_fluid_box_pipe_connections(1)) do
      if c.target and c.target.valid then
        local pos = c.target_position
        if target or c.connection_type ~= "normal" or not pos
          or math.floor(pos.x) ~= port.x-v.dx or math.floor(pos.y) ~= port.y-v.dy then
          return nil
        end
        target=c.target
      end
    end
    return target
  end

  local function extend(port, choices, interior)
    local old=assert(surface.find_entity("pipe",{port.x+0.5,port.y+0.5}))
    for _,c in ipairs(choices) do
      local v=c.v
      local consumer
      local inward
      if interior then
        consumer=inward_consumer(old,port,v)
      else
        inward=surface.find_entities_filtered{position={port.x-v.dx+0.5,port.y-v.dy+0.5},type={"pipe","pipe-to-ground","assembling-machine"}}
      end
      if consumer or (inward and next(inward)) then
        for span=2,10 do
          local x,y=port.x+v.dx*span,port.y+v.dy*span
          local direction=(v.direction+8)%16
          if inside(x,y)==interior and not blocked[key(x,y)]
            and surface.can_place_entity{name="pipe-to-ground",position={x+0.5,y+0.5},direction=interior and direction or nil,force=args.force}
            and clear_fluid(x+v.dx,y+v.dy,port)
            and clear_fluid(x+2*v.dx,y+2*v.dy,port) then
            local from={x=port.x+0.5,y=port.y+0.5}
            old.destroy()
            local near=surface.create_entity{name="pipe-to-ground",position=from,direction=v.direction,force=args.force}
            if not interior then assert(near) end
            local far=surface.create_entity{name="pipe-to-ground",position={x+0.5,y+0.5},direction=direction,force=args.force}
            if not interior then assert(far) end
            if not interior or (near and far and matches_connection(near,consumer,"normal")
              and matches_connection(near,far,"underground") and matches_connection(far,near,"underground")) then
              plan.placed=plan.placed+1;block(x,y)
              port.x,port.y,port.direction=x,y,v.direction
              port.approach={x=x+v.dx,y=y+v.dy}
              reserve_fluid(x+v.dx,y+v.dy,port.name)
              reserve_fluid(x+2*v.dx,y+2*v.dy,port.name)
              area.left_top={x=math.min(area.left_top.x,x),y=math.min(area.left_top.y,y)}
              area.right_bottom={x=math.max(area.right_bottom.x,x+1),y=math.max(area.right_bottom.y,y+1)}
              bs.width=area.right_bottom.x-area.left_top.x;bs.height=area.right_bottom.y-area.left_top.y
              return true
            end
            -- Another underground endpoint may claim one of the new mouths.
            -- Leave the original factory unchanged before trying another cell.
            if near then near.destroy() end
            if far then far.destroy() end
            old=assert(surface.create_entity{name="pipe",position=from,force=args.force})
          end
        end
      end
    end
  end

  local deferred={}
  for _, port in ipairs(plan.supply_ports) do
    if port.type == "item" then
      assert(not port.rate or port.rate <= bs.belt_set.items_per_sec + 1e-7,
        "External row exceeds belt capacity: " .. port.name)
    else
      local choices = {}
      for _, v in ipairs(vectors) do
        local x,y=port.x+v.dx,port.y+v.dy
        choices[#choices+1]={x=x,y=y,v=v,distance=math.min(x-area.left_top.x,
          area.right_bottom.x-x,y-area.left_top.y,area.right_bottom.y-y)}
      end
      table.sort(choices,function(a,b)
        if a.distance~=b.distance then return a.distance<b.distance end
        return a.v.direction<b.v.direction
      end)
      for _, c in ipairs(choices) do
        if clear_fluid(c.x,c.y,port) and clear_fluid(c.x+c.v.dx,c.y+c.v.dy,port) then
          port.direction=c.v.direction
          port.approach={x=c.x,y=c.y}
          reserve_fluid(c.x,c.y,port.name)
          reserve_fluid(c.x+c.v.dx,c.y+c.v.dy,port.name)
          break
        end
      end
      if not port.approach and not extend(port,choices,false) then
        deferred[#deferred+1]={port=port,choices=choices}
      end
    end
  end
  -- Reserve the normal ports first. A buried interior exit must not take
  -- the only approach of an input on the next machine in the same row.
  for _,entry in ipairs(deferred) do
    assert(extend(entry.port,entry.choices,true),
      "No free external pipe connection: " .. entry.port.name)
  end
end

-- Place labels beside the outer ends, keeping the continuation lanes open.
function supply.displays(surface, force, area, plan, ru)
  local function key(x,y) return x .. ":" .. y end
  local ports, labels = {}, {}
  local function collect(group, label, surplus)
    for _,p in ipairs(group or {})do
      if surplus == nil or surplus == (p.role == "surplus") then
        ports[#ports+1]=p
        labels[p]=label
        if p.role == "supplement" then
          labels[p]=string.format(ru and "Доп. вход %.3g/мин" or "Supplement %.3g/min",p.rate*60)
        elseif p.role == "surplus" then
          labels[p]=string.format(ru and "Избыток: отвод %.3g/мин" or "Surplus: drain %.3g/min",p.rate*60)
        end
      end
    end
  end
  collect(plan.supply_ports, ru and "Вход" or "Input")
  collect(plan.waste_ports, ru and "Порча и избыток" or "Spoilage and surplus")
  for _,p in ipairs(plan.heat and plan.heat.ports or {})do
    p.type="item"
    labels[p]=string.format(ru and "Тепло ≥ %.3g МВт при ≥ %d °C" or "Heat ≥ %.3g MW at ≥ %d °C",
      p.watts/1e6,p.temperature)
    ports[#ports+1]=p
  end
  local output=ru and "Выход" or "Output"
  for _,port in ipairs(plan.fluid_exports or {})do
    port.name,port.type,port.direction=port.fluid,"fluid",defines.direction.south
  end
  collect(plan.item_exports,output,true)
  collect(plan.fluid_exports,output,true)
  local required=#ports
  collect(plan.item_exports,output,false)
  collect(plan.fluid_exports,output,false)
  local outward,ends,lanes={},{},{}
  for _,v in ipairs(vectors)do outward[v.direction]=v;lanes[v.direction]={} end
  for _,p in ipairs(ports)do
    local v=outward[p.direction]
    if not v then return nil,nil,{},"no-display:" .. p.type .. "/" .. p.name end
    local k=key(p.x,p.y)
    ends[k]=(ends[k] or 0)+1
    local row,along=v.dx~=0 and p.y or p.x,p.x*v.dx+p.y*v.dy
    local lane=lanes[p.direction]
    lane[row]=math.min(lane[row] or along,along)
  end
  local function in_lane(x,y)
    for _,v in ipairs(vectors)do
      local start=lanes[v.direction][v.dx~=0 and y or x]
      if start and x*v.dx+y*v.dy>=start then return true end
    end
    return false
  end
  local function end_count(x,y)
    local n=0
    for _,v in ipairs(vectors)do if ends[key(x+v.dx,y+v.dy)] then n=n+1 end end
    return n
  end
  local available,used={},{}
  local function candidate(x,y,adjacent)
    local k=key(x,y)
    if available[k]==nil then
      -- A display doesn't join a fluid network. Only its continuation, not
      -- the routing buffer around it, has to stay clear of displays.
      if not in_lane(x,y) then
        local chunk={x=math.floor(x/32),y=math.floor(y/32)}
        if not surface.is_chunk_generated(chunk) then
          surface.request_to_generate_chunks({x+0.5,y+0.5},1)
          surface.force_generate_chunk_requests()
        end
        available[k]=surface.can_place_entity{name="display-panel",position={x+0.5,y+0.5},force=force}
      else
        available[k]=false
      end
    end
    -- A label touching two distinct ends would be ambiguous even with correct tags.
    if available[k] and not used[k] and end_count(x,y)==(adjacent and 1 or 0) then
      return {x=x,y=y,k=k}
    end
  end

  local spots={}
  local function choose(i,c)
    if not c then return false end
    used[c.k],spots[i]=true,c
    return true
  end

  -- No side cell is shared between different ends. Assign all side cells
  -- before a fallback can consume one (including mixed inputs on one end).
  local function nearby(i,p)
    local v=outward[p.direction]
    if not choose(i,candidate(p.x-v.dy,p.y+v.dx,true)) then
      choose(i,candidate(p.x+v.dy,p.y-v.dx,true))
    end
  end
  for i=1,required do nearby(i,ports[i]) end
  local created={}
  -- A crowded edge can leave both sides occupied. Extend a single input
  -- into its reserved approach only if the new belt feeds just that end.
  for i,p in ipairs(plan.supply_ports or {})do
    local old=key(p.x,p.y)
    if not spots[i] and p.type=="item" and ends[old]==1 then
      local v=outward[p.direction]
      local x,y=p.x+v.dx,p.y+v.dy
      local tail=surface.find_entities_filtered{position={p.x+0.5,p.y+0.5},type="transport-belt"}[1]
      if tail and tail.direction==p.direction and not next(tail.belt_neighbours.inputs)
        and (x<area.left_top.x or x>=area.right_bottom.x or y<area.left_top.y or y>=area.right_bottom.y)
        and not used[key(x-v.dy,y+v.dx)] and not used[key(x+v.dy,y-v.dx)] then
        local c=candidate(x-v.dy,y+v.dx,false) or candidate(x+v.dy,y-v.dx,false)
        local args={name=tail.name,position={x+0.5,y+0.5},direction=p.direction,force=force}
        if c and surface.can_place_entity(args) then
          local belt=surface.create_entity(args)
          if belt then
            local edges=belt.belt_neighbours
            if not next(edges.inputs) and #edges.outputs==1 and edges.outputs[1]==tail then
              created[#created+1]=belt
              plan.placed=plan.placed+1
              ends[old],ends[key(x,y)]=nil,1
              p.x,p.y=x,y
              choose(i,c)
            else
              belt.destroy()
            end
          end
        end
      end
    end
  end
  local offsets
  for i,p in ipairs(ports)do
    if i>required then nearby(i,p) end
    if not spots[i] then
      if not offsets then
        -- shortcut: don't leave a label farther than 8 tiles from its input;
        -- report a placement error if the neighborhood has no safe cell.
        offsets={}
        for a=-8,8 do for b=-8,8 do
          local d=a*a+b*b
          if b~=0 and d>1 and d<=64 then offsets[#offsets+1]={a=a,b=b,d=d} end
        end end
        table.sort(offsets,function(a,b)
          if a.d~=b.d then return a.d<b.d end
          if a.a~=b.a then return a.a>b.a end  -- prefer the outside on a tie
          return a.b>b.b
        end)
      end
      local v=outward[p.direction]
      for _,o in ipairs(offsets)do
        local c=candidate(p.x+o.a*v.dx-o.b*v.dy,p.y+o.a*v.dy+o.b*v.dx,false)
        if choose(i,c) then break end
      end
      if not spots[i] and i<=required then return nil,nil,created,"no-display:" .. p.type .. "/" .. p.name end
    end
  end

  plan.unlabelled_products=0
  for i,port in ipairs(ports)do
    local spot=spots[i]
    if spot then
      local x,y=spot.x,spot.y
      local panel=surface.create_entity{name="display-panel",
        position={x+0.5,y+0.5},force=force}
      if not panel then
        return nil,nil,created,"display-create:" .. (port.type or "item") .. "/" .. port.name
      end
      created[#created+1]=panel
      panel.display_panel_icon={type=port.type or "item",name=port.icon or port.name}
      panel.display_panel_text=labels[port]
      panel.display_panel_always_show=true
      panel.display_panel_show_in_chart=true
      plan.placed=plan.placed+1
      area.left_top={x=math.min(area.left_top.x,x),y=math.min(area.left_top.y,y)}
      area.right_bottom={x=math.max(area.right_bottom.x,x+1),y=math.max(area.right_bottom.y,y+1)}
      port.display={x=x,y=y,fallback=(math.abs(x-port.x)+math.abs(y-port.y)~=1) or nil}
    else
      plan.unlabelled_products=plan.unlabelled_products+1
    end
  end
  return area.right_bottom.x-area.left_top.x,area.right_bottom.y-area.left_top.y,created
end

function supply.issue_counts(plan)
  local q = plan.routing_issues or {}
  return q.belts or 0, q.fluids or 0, q.ingredients or 0, q.lane_deficits or 0, q.placements or 0,
    (q.belt_network or 0) + (q.fluid_network or 0)
end

local function heat_description(plan, ru)
  local lines={}
  for i,p in ipairs(plan and plan.heat and plan.heat.ports or {})do
    lines[i]=string.format(ru and "\nВход тепла %d — ≥ %.3g МВт при ≥ %d °C."
      or "\nHeat inlet %d — ≥ %.3g MW at ≥ %d °C.",i,p.watts/1e6,p.temperature)
  end
  return table.concat(lines)
end

-- Blueprint descriptions are stored as plain strings, including after export.
local rate_explanations = {
  ["machine-count"] = {"the plan uses whole machines", "число машин округлено до целого"},
  ["transport"] = {"belts or inserters limit output", "конвейеры или манипуляторы ограничивают выпуск"},
  ["circuit"] = {"a circuit limits output", "выпуск регулирует сигнальная сеть"},
  ["circuit-placement"] = {"no space for a powered timer", "нет места для таймера с питанием"},
  ["circuit-unavailable"] = {"combinators unavailable here", "комбинаторы недоступны"},
  ["headroom"] = {"includes reserve capacity", "учтён резерв мощности"},
  ["mixed-outlet"] = {"clear spoilage from the output belt", "отводите порчу с выходного конвейера"},
  ["coupled-output"] = {"a blocked by-product outlet can reduce output", "если не отводить побочный продукт, выпуск может снизиться"},
  ["shared-output"] = {"this product feeds other machines and has no separate outlet", "продукт поступает в другие машины и не имеет отдельного выхода"},
}

function supply.blueprint_description(plan, ru)
  local text = (ru
    and "Подведите ресурсы к отмеченным входам, подайте питание и держите выходы свободными."
    or "Connect the marked inputs, supply power, and keep the outputs clear.")
    .. heat_description(plan, ru)
  local belts, pipes, ingredients, capacity, placements = supply.issue_counts(plan)
  local unmerged = (plan.routing_issues or {}).unmerged or 0
  local warnings = {}
  local function note(count, en, russian)
    if count > 0 then warnings[#warnings+1] = string.format(ru and russian or en, count) end
  end
  note(belts, "Unconnected belt inputs: %d", "Неподключённые входы конвейеров: %d")
  note(unmerged, "Unmerged outputs: %d", "Необъединённые выходы: %d")
  note(math.max(pipes, plan.skipped_fluids or 0), "Pipe connections to check: %d", "Трубные подключения для проверки: %d")
  note(ingredients, "Missing ingredient feeds: %d", "Ингредиенты без подачи: %d")
  note(capacity, "Inputs with insufficient belt capacity: %d", "Входы с недостаточной пропускной способностью: %d")
  note(placements, "Placement failures: %d", "Ошибки размещения: %d")
  note((plan.routing_issues or {}).belt_network or 0, "Belt network issues: %d", "Проблемы в сети конвейеров: %d")
  note((plan.routing_issues or {}).fluid_network or 0, "Fluid network issues: %d", "Проблемы в сети труб: %d")
  note(plan.unlabelled_products or 0, "Unmarked outputs: %d", "Выходы без меток: %d")
  if #warnings > 0 then
    text = text .. (ru and "\nПроверьте чертёж:" or "\nCheck the blueprint:") .. "\n• " .. table.concat(warnings, "\n• ")
  end
  local fallback=0
  for _,port in ipairs(plan.supply_ports or {})do
    if port.display and port.display.fallback then fallback=fallback+1 end
  end
  if fallback>0 then
    text = text .. (ru and "\nМетки в стороне от входов: " or "\nMarkers offset from their inputs: ") .. fallback .. "."
  end
  if #(plan.waste_ports or {})>0 then
    text = text .. (ru and "\nОтводите порчу и лишние побочные продукты через отдельные выходы."
      or "\nKeep the spoilage and surplus outlets clear.")
  end
  if (plan.rate_outlet_issues or 0)>0 then
    text = text .. (ru and "\nВыпуск может быть ниже цели. Проверьте выходы продукции и отходов."
      or "\nOutput may fall short. Check the product and waste outlets.")
  end
  local keys={}
  for key in pairs(plan.target_rates or {})do keys[#keys+1]=key end
  table.sort(keys)
  for _,key in ipairs(keys)do
    local target=plan.target_rates[key]
    local reasons={}
    for reason in pairs(target.reasons)do reasons[#reasons+1]=rate_explanations[reason][ru and 2 or 1] end
    table.sort(reasons)
    local kind,name=key:match("^([^/]+)/(.+)$")
    local estimate=target.expected
      and string.format(ru and "Оценка на одну копию: %.4g/мин"
        or "Estimated per copy: %.4g/min",target.expected*60)
      or (ru and "Выпуск на одну копию не удалось оценить" or "No reliable estimate per copy")
    text = text .. string.format(ru and "\n[%s=%s] Цель на одну копию: %.4g/мин. %s%s."
      or "\n[%s=%s] Target per copy: %.4g/min. %s%s.",
      kind,name,target.requested*60,estimate,
      #reasons>0 and " (" .. table.concat(reasons,", ") .. ")" or "")
  end
  return text
end

function supply.set_icons(stack, targets, compact)
  local icons,seen={},{}
  for _,target in ipairs(targets or {})do
    local kind,name=target.kind or "item",target.name
    if name and prototypes[kind][name] and not seen[kind.."/"..name] then
      seen[kind.."/"..name]=true
      icons[#icons+1]={index=#icons+1,signal={type=kind,name=name}}
      if #icons==(compact and 3 or 4) then break end
    end
  end
  if compact then
    icons[#icons+1]={index=#icons+1,signal={type="virtual",name="signal-C"}}
  end
  if #icons>0 then stack.preview_icons=icons end
end

function supply.prepare(surface, force, area, plan, belt, created_entities, ru)
  if plan.heat and plan.heat.error then return nil,nil,plan.heat.error,{} end
  if plan.supply_ports then
    supply_belts.join(surface,force,plan,belt,created_entities)
    for _,port in ipairs(plan.supply_ports)do port.tail=nil end
  end
  -- The display pass can expand the annotation bbox beyond the factory area;
  -- generate that complete candidate region before exporting it.
  local w,h,created,err=supply.displays(surface,force,area,plan,ru)
  if not w then
    for _,e in ipairs(created or {})do if e.valid then e.destroy() end end
    return nil,nil,err,created
  end
  return w,h,nil,created
end

function supply.blueprint(stack, surface, force, area, plan, keep, belt, created_entities, ru)
  local w,h,problem,created=supply.prepare(surface,force,area,plan,belt,created_entities,ru)
  if not w then return nil,nil,problem,created end
  local mapping=stack.create_blueprint{surface=surface,force=force,area=area}
  local displays,connectors={},{}
  for number,entity in pairs(mapping)do
    if entity.name=="display-panel" then
      local p=entity.position
      displays[math.floor(p.x) .. ":" .. math.floor(p.y)]=number
    elseif entity.type=="transport-belt" or entity.type=="underground-belt"
      or entity.type=="pipe" or entity.type=="pipe-to-ground" or entity.type=="loader-1x1"
      or entity.type=="loader" or entity.type=="heat-pipe" then
      local p=entity.position
      connectors[math.floor(p.x) .. ":" .. math.floor(p.y)]=number
    end
  end
  local ports={}
  for _, port in ipairs(plan and plan.supply_ports or {}) do
    local k=port.x .. ":" .. port.y
    ports[k]=ports[k] or {}
    ports[k][#ports[k]+1]=port
  end
  for _,port in ipairs(plan.supply_ports or {})do
    local d=port.display
    if not (d and displays[d.x .. ":" .. d.y] and connectors[port.x .. ":" .. port.y]) then
      for _,e in ipairs(created)do if e.valid then e.destroy()end end
      return nil,nil,"display-export:" .. (port.type or "item") .. "/" .. port.name
    end
  end
  for k,tagged in pairs(ports)do stack.set_blueprint_entity_tag(connectors[k],"aether-architect-supplies",tagged) end
  for _,port in ipairs(plan.heat and plan.heat.ports or {})do
    local number=assert(connectors[port.x .. ":" .. port.y], "missing heat port in blueprint")
    stack.set_blueprint_entity_tag(number,"aether-architect-heat",port)
  end
  for _,port in ipairs(plan.fluid_exports or {})do
    local number=connectors[port.x .. ":" .. port.y]
    if not number then
      for _,e in ipairs(created)do if e.valid then e.destroy()end end
      return nil,nil,"fluid-export:" .. port.fluid
    end
    stack.set_blueprint_entity_tag(number,"aether-architect-fluid-export",port.fluid)
    stack.set_blueprint_entity_tag(number,"aether-architect-product",port)
  end
  for _,port in ipairs(plan.waste_ports or {})do
    local number=assert(connectors[port.x .. ":" .. port.y], "missing waste outlet in blueprint")
    stack.set_blueprint_entity_tag(number,"aether-architect-waste-export",true)
  end
  for _,port in ipairs(plan.item_exports or {})do
    local number=assert(connectors[port.x .. ":" .. port.y], "missing item outlet in blueprint")
    stack.set_blueprint_entity_tag(number,"aether-architect-item-export",port.name)
    stack.set_blueprint_entity_tag(number,"aether-architect-product",port)
  end
  stack.blueprint_description=supply.blueprint_description(plan,ru)
  -- a non-kept build leaves the scratch lab clean: the outer labels were
  -- created directly on the real surface, not through the build's traced
  -- create list, so the caller's area cleanup would not see them
  if not keep then
    for _,e in ipairs(created)do if e.valid then e.destroy() end end
  end
  return w,h
end

return supply
