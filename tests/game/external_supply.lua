local P=require("__MOD__/scripts/pipeline")
local Compact=require("__MOD__/scripts/compact")
local Verify=require("__MOD__/scripts/verify")
local staged_classic=__STAGED_CLASSIC__
local queued=__QUEUED__
local Jobs=(staged_classic or queued) and require("__MOD__/scripts/jobs")
local accuracy=__ACCURACY__
local Supply=require("__MOD__/scripts/supply")
local route_work
do
 local router=require("__MOD__/scripts/router")
 local finish_routes=router.route_finish
 router.route_finish=function(params,rs,budget)
  local result=finish_routes(params,rs,budget)
  if not result then return end
  if route_work then
   route_work.builds=route_work.builds+1
   route_work.passes=route_work.passes+rs.pass
   route_work.reused=route_work.reused+(rs.reused_passes or 0)
   route_work.expansions=route_work.expansions+rs.total_expansions
  end
  return result
 end
end
local isolation
local specs={{"military","military-science-pack",45},{"production","production-science-pack",45},{"circuits","advanced-circuit",60},{"chemical","chemical-science-pack",45},{"chemical100","chemical-science-pack",100},{"battery250","battery",250},{"accumulator250","accumulator",250},{"rails","rail",240},{"iron","iron-plate",1800},{"battery-chain","battery",250},{"chemical-capacity","chemical-science-pack",220}}
local planet_name=__PLANET__
local planet_surface
local planet_cases={
 nauvis={{"accumulator250","accumulator",250},{"chemical100","chemical-science-pack",100},
  {"blocked-recipe","metallurgic-science-pack",12,blocked="pressure"},
  {"blocked-machine","oxide-asteroid-chunk",12,blocked="gravity",machine="crusher"}},
 vulcanus={{"metallurgic","metallurgic-science-pack",12,external={"item/tungsten-carbide","item/tungsten-plate"},
  expected={ ["metallurgic-science-pack"]="foundry", ["copper-ore-melting"]="foundry" }},
  {"molten-copper-export","molten-copper",6000,kind="fluid",belt="fast-transport-belt",
   recipe_for={ ["fluid/molten-copper"]="molten-copper-from-lava" },
   expected={ ["molten-copper-from-lava"]="foundry" },waste_product="stone",multiple_sources=true},
  {"molten-iron-export-reuse","molten-iron",600,kind="fluid",fluid_feed_per_tick={lava=1/3},
   recipe_for={ ["fluid/molten-iron"]="molten-iron-from-lava" },
   expected={ ["molten-iron-from-lava"]="foundry", ["stone-brick"]="electric-furnace" },
   coproduct={kind="item",name="stone-brick",rate=10}},
  {"metallurgic-lava","metallurgic-science-pack",12,external={"item/tungsten-carbide","item/tungsten-plate"},
   recipe_for={ ["fluid/molten-copper"]="molten-copper-from-lava" },
   expected={ ["metallurgic-science-pack"]="foundry", ["molten-copper-from-lava"]="foundry" }, waste_product="stone"},
  {"casting-lava-reuse","iron-plate",60, coproduct={kind="item",name="stone-brick",rate=1},
   recipe_for={ ["item/iron-plate"]="casting-iron", ["fluid/molten-iron"]="molten-iron-from-lava" },
   expected={ ["casting-iron"]="foundry", ["molten-iron-from-lava"]="foundry", ["stone-brick"]="electric-furnace" }},
  {"blocked-recipe","electromagnetic-science-pack",12,blocked="magnetic-field"}},
 fulgora={{"electromagnetic","electromagnetic-science-pack",12,
  external={"item/supercapacitor","item/accumulator","item/holmium-ore","item/stone","fluid/heavy-oil"},
  expected={ ["electromagnetic-science-pack"]="electromagnetic-plant", electrolyte="electromagnetic-plant",
   ["holmium-solution"]="chemical-plant" }},
  {"blocked-recipe","agricultural-science-pack",12,blocked="pressure"}},
 gleba={{"agricultural","agricultural-science-pack",12,external={"item/pentapod-egg","item/nutrients"},
  feed_interval={nutrients=60},monitor=true,
  expected={ ["agricultural-science-pack"]="biochamber", bioflux="biochamber" }},
  {"bioflux","bioflux",60,external={"item/yumako-mash","item/jelly","item/nutrients"},
   feed_interval={nutrients=60},expected={bioflux="biochamber"}},
  {"blocked-recipe","cryogenic-science-pack",12,blocked="pressure"}},
 aquilo={{"lithium","lithium-plate",12,external={"item/holmium-plate","fluid/ammonia","fluid/lithium-brine"},
  expected={ lithium="cryogenic-plant", ["lithium-plate"]="electric-furnace" }},
  {"lithium-smelting","lithium-plate",12,external={"item/lithium"},
   expected={ ["lithium-plate"]="electric-furnace" }},
  {"ice-platform","ice-platform",12,external={"item/ice","fluid/ammonia"}},
  {"blocked-recipe","metallurgic-science-pack",12,blocked="pressure"}},
}
if planet_name then specs=assert(planet_cases[planet_name]) end
local additional_cases={
 {"cable-default","copper-cable",300,inputs={"item/copper-plate"}},
 {"cable-explicit","copper-cable",300,inputs={"item/copper-plate"},inserter="inserter"},
 {"cable-lane","copper-cable",450,inputs={"item/copper-plate"},inserter="inserter"},
 {"full-cable","copper-cable",900,inputs={"item/copper-plate"}},
 {"parallel-cable","copper-cable",1490,inputs={"item/copper-plate"}},
 {"parallel-metals","iron-plate",3750,inputs={"item/iron-ore","item/copper-ore"},
  coproduct={kind="item",name="copper-plate",rate=1762.5},
  recipe_for={["item/iron-plate"]="iron-plate",["item/copper-plate"]="copper-plate"},
  machine_for={["iron-plate"]="electric-furnace",["copper-plate"]="electric-furnace"}},
 {"smelt-limit","iron-plate",75000,inputs={"item/iron-ore"},machines=2000,
  recipe_for={["item/iron-plate"]="iron-plate"},machine_for={["iron-plate"]="electric-furnace"}},
 {"cable-express","copper-cable",450,inputs={"item/copper-plate"},belt="express-transport-belt"},
 {"split-circuits","electronic-circuit",260},
 {"parallel-circuits","electronic-circuit",482},
 {"slow-processors","processing-unit",60,inserter="inserter"},
 {"shared-inputs","production-science-pack",42},
 {"reserve-auto","copper-cable",960,surplus="auto"},
 {"reserve-segments","electronic-circuit",480,segments=4,surplus="5"},
 {"shared-cable","electronic-circuit",120,coproduct={kind="item",name="copper-cable",rate=5}},
 {"productive-cable","electronic-circuit",93,coproduct={kind="item",name="copper-cable",rate=5},
  effects={productivity=0.25}},
 {"shared-circuits","advanced-circuit",90,coproduct={kind="item",name="electronic-circuit",rate=30}},
 {"gas-export","petroleum-gas",540,kind="fluid",inputs={"fluid/crude-oil"}},
 {"long500","long-handed-inserter",500,belt="turbo-transport-belt",adjacent=true,
  inputs={"item/iron-plate","item/copper-plate","item/steel-plate","item/electronic-circuit"}},
 {"silo1","rocket-silo",1,belt="turbo-transport-belt",extended=5,adjacent=true,
  inputs={"item/iron-plate","item/copper-plate","item/steel-plate","item/electronic-circuit",
    "item/plastic-bar","fluid/sulfuric-acid","fluid/lubricant"}},
 {"superconductor","superconductor",60},
 {"casting","iron-plate",1800},
 {"shared-battery","accumulator",72,coproduct={kind="item",name="battery",rate=65}},
 {"segment","electronic-circuit",240,segments=2,expected={["electronic-circuit"]="electromagnetic-plant"}},
 {"sulfuric-export","sulfuric-acid",120,kind="fluid",external={"item/sulfur"},
  recipe_for={["fluid/sulfuric-acid"]="sulfuric-acid"}},
 {"electric-engine","electric-engine-unit",120},
 {"rocket-fuel","rocket-fuel",45},
 {"low-density","low-density-structure",180},
 {"circuits200","advanced-circuit",200,belt="turbo-transport-belt",inputs={"item/copper-plate","item/iron-plate","item/coal","fluid/petroleum-gas"}},
 {"red100","automation-science-pack",100,belt="turbo-transport-belt",inputs={"item/copper-ore","item/iron-ore"}},
 {"god-module","god-module",10,external={"item/advanced-circuit","item/electronic-circuit",
  "item/processing-unit","item/tungsten-carbide","item/biter-egg","item/spoilage"}},
 {"four-input-module","speed-module-3",15,extended=4,
  external={"item/advanced-circuit","item/electronic-circuit","item/processing-unit","item/tungsten-carbide"}},
 {"five-input-armor","mech-armor",3,extended=5,
  external={"item/power-armor-mk2","item/holmium-plate","item/processing-unit",
    "item/supercapacitor","item/copper-plate","item/plastic-bar","fluid/light-oil"}},
 {"five-input-silo","rocket-silo",2,extended=5,belt="turbo-transport-belt",
  external={"item/concrete","item/processing-unit"}},
}
local requested={__CASES__}
if next(requested) then
 if not planet_name then
  for _,spec in ipairs(additional_cases) do specs[#specs+1]=spec end
 end
 local selected={}
 for _,spec in ipairs(specs) do
  if requested[spec[1]] then
   selected[#selected+1]=spec
   requested[spec[1]]=nil
  end
 end
 assert(not next(requested),"unknown case for this surface: "..tostring(next(requested)))
 specs=selected
end
local selected_mode=__MODE__
local modes=selected_mode and {selected_mode} or {"classic","compact"}
local case_count=#specs*#modes
local report={status="running",engine=script.active_mods.base,active_mods=script.active_mods,scenarios={},space_age=script.active_mods["space-age"] or false}
local current,force,index,fixtures,done=nil,nil,1,{},false
local warmup,window=__WARMUP__,__MEASUREMENT__
if queued then
 Jobs.owners.supply_test={
  finished=function(_,built,bp)
   if not bp or not bp.valid_for_read or not current.bp.set_stack(bp) then
    current.error="queued generation did not return a blueprint"
   else
    current.built=built
   end
   current.wait.stop()
  end,
  failed=function(_,error_message) current.error=error_message end,
 }
end
local function write()helpers.write_file("supply-acceptance.json",helpers.table_to_json(report),false)end
local function surface(name)
 local s=game.create_surface(name,{default_enable_all_autoplace_controls=false})
 s.generate_with_lab_tiles=true
 s.request_to_generate_chunks({0,0},1);s.force_generate_chunk_requests()
 return s
end
local function prepare_placement(s,entities)
 local x_limit,y_limit=16,16
 for _,e in ipairs(entities)do
  x_limit=math.max(x_limit,math.ceil(math.abs(e.position.x))+16)
  y_limit=math.max(y_limit,math.ceil(math.abs(e.position.y))+16)
 end
 -- A fixed square clips tall factories. Include the external approaches on every side.
 for x=math.floor(-x_limit/32),math.ceil(x_limit/32)-1 do
  for y=math.floor(-y_limit/32),math.ceil(y_limit/32)-1 do
   if not s.is_chunk_generated({x,y}) then s.request_to_generate_chunks({32*x+16,32*y+16},0) end
  end
 end
 s.force_generate_chunk_requests()
 if not planet_surface then return end
 local area={{-x_limit,-y_limit},{x_limit,y_limit}}
 for _,e in pairs(planet_surface.find_entities_filtered{area=area})do e.destroy()end
 local tiles,underlay={},{}
 local support={}
 for _,name in ipairs({"foundation","ice-platform"})do
  local placement=prototypes.item[name].place_as_tile_result
  for _,tile in ipairs(placement.tile_condition)do support[tile.name]=placement.result.name end
 end
 for x=-x_limit,x_limit-1 do for y=-y_limit,y_limit-1 do
  local tile=planet_surface.get_tile(x,y)
  if support[tile.name] then underlay[#underlay+1]={name=support[tile.name],position={x,y}} end
  tiles[#tiles+1]={name="concrete",position={x,y}}
 end end
 planet_surface.set_tiles(underlay)
 planet_surface.set_tiles(tiles)
end
local vector={[0]={0,-1},[4]={1,0},[8]={0,1},[12]={-1,0}}
local fuel_name="solid-fuel"
local function connect_heat(f, ports)
 local s=f.surface
 f.heat_ports=ports
 for _,entry in ipairs(ports)do
  local p=entry.entity.position
  local port=entry.port
  local v=assert(vector[port.direction])
  local panel=assert(s.find_entity("display-panel",{p.x+port.display.x-port.x,p.y+port.display.y-port.y}))
  assert(panel.display_panel_text:find("Heat",1,true),"heat label lost on import")
  entry.external={}
  for d=1,2 do
   entry.external[d]=assert(s.create_entity{name=entry.entity.name,position={p.x-v[1]*d,p.y-v[2]*d},force=force})
  end
  local source={name="heating-tower",position={p.x-v[1]*4,p.y-v[2]*4},force=force}
  assert(s.can_place_entity(source),"heat source approach obstructed")
  entry.tower=assert(s.create_entity(source))
  entry.added=0
 end
end
local function heating_stats(f)
 local energy,stored,min_pipe,min_port=0,0,math.huge,math.huge
 for _,entry in ipairs(f.heat_ports)do
  local tower=entry.tower
  local effect=tower.prototype.burner_prototype.effectivity
  local fuel=prototypes.item[fuel_name].fuel_value
  energy=energy+effect*((entry.added-tower.get_fuel_inventory().get_item_count(fuel_name))*fuel
   -tower.burner.remaining_burning_fuel)
  stored=stored+tower.temperature*tower.prototype.heat_buffer_prototype.specific_heat
  min_port=math.min(min_port,entry.entity.temperature)
  for _,pipe in ipairs(entry.external)do stored=stored+pipe.temperature*pipe.prototype.heat_buffer_prototype.specific_heat end
 end
 for _,e in ipairs(f.factory_heat_pipes)do
  stored=stored+e.temperature*e.prototype.heat_buffer_prototype.specific_heat
  min_pipe=math.min(min_pipe,e.temperature)
 end
 return energy,stored,min_pipe,min_port
end
local function isolated_ports()
 local s=surface("fluid-isolation-check")
 local plan={blocked={},placed=0,supply_ports={{type="fluid",name="petroleum-gas",x=0,y=4},{type="fluid",name="water",x=1,y=3}}}
 for _,spec in ipairs({{"pipe",0,4},{"pipe",1,3},{"pipe",2,3},{"pipe-to-ground",1,4,12},{"pipe-to-ground",5,4,4},{"stone-wall",1,2}})do
  assert(s.create_entity{name=spec[1],position={spec[2]+.5,spec[3]+.5},direction=spec[4]or 0,force=force})
  plan.blocked[#plan.blocked+1]={x=spec[2],y=spec[3]};plan.placed=plan.placed+1
 end
 local bs={plan=plan,area={left_top={x=0,y=0},right_bottom={x=8,y=8}},width=8,height=8,belt_set={items_per_sec=15}}
 Supply.decorate({force=force},bs,s)
 assert(plan.supply_ports[2].x<0,"isolation fixture did not exercise underground fallback")
 local sources={};local vector={[0]={0,-1},[4]={1,0},[8]={0,1},[12]={-1,0}}
 for _,port in ipairs(plan.supply_ports)do
  local v=vector[port.direction];local pipe
  for distance=1,2 do
   local pos={port.x+.5-v[1]*distance,port.y+.5-v[2]*distance}
   assert(s.can_place_entity{name="pipe",position=pos,force=force},"isolation approach blocked")
   pipe=assert(s.create_entity{name="pipe",position=pos,force=force})
  end
  sources[#sources+1]={entity=pipe,name=port.name}
 end
 return {surface=s,sources=sources,tick=game.tick}
end
local function finish(c,built)
 local bp=c.bp;assert(bp.is_blueprint_setup(),"empty blueprint")
 local exported=bp.export_stack();helpers.write_file(c.name..".txt",exported,false);bp.clear();assert(bp.import_stack(exported)==0)
 local entities=bp.get_blueprint_entities();local raw={};local chests={}
 for _,e in ipairs(entities)do
  if e.name=="infinity-chest"then
   local filter=e.infinity_settings and e.infinity_settings.filters and e.infinity_settings.filters[1]
   if filter then raw[e.entity_number]=filter.name end
   e.name="steel-chest";e.infinity_settings=nil
  elseif e.tags and e.tags.aether_supply then raw[e.entity_number]=e.tags.aether_supply.name end
 end
 bp.set_blueprint_entities(entities)
 local drain=built.plan.drain_exit
 local dx,dy=0,0
 if planet_name and drain then
  for _,e in ipairs(entities)do
   if e.tags and e.tags["aether-architect-supplies"] then
    local port=e.tags["aether-architect-supplies"][1]
    dx,dy=e.position.x-port.x-.5,e.position.y-port.y-.5
    break
   end
  end
 end
 for _,e in ipairs(entities)do
  bp.set_blueprint_entity_tag(e.entity_number,"test_number",e.entity_number)
  if planet_name and drain and e.position.x==drain.x+.5+dx and e.position.y==drain.y+.5+dy then
   bp.set_blueprint_entity_tag(e.entity_number,"test_drain",true)
  end
 end
 local s=planet_surface or surface(c.name.."-portable")
 prepare_placement(s,entities)
 if c.spec.effects then s.global_effect=c.spec.effects end
 local ghosts=bp.build_blueprint{surface=s,force=force,position={0,0},
  build_mode=planet_name and defines.build_mode.normal or defines.build_mode.forced}
 assert(#ghosts==#entities,"blueprint placement count: "..#ghosts.."/"..#entities)
 local f={surface=s,machines={},feeds={},waste_ports={},item_exports={},started=game.tick,delivered=0,produced_before=0,samples={0,0,0,0,0},coproduct=c.spec.coproduct,waste_product=c.spec.waste_product}
 local annotated,heat_ports={},{}
 f.factory_entities={};f.factory_heat_pipes={}
 local counts={};local belts,underground=0,0;local xmin,ymin,xmax,ymax=1e9,1e9,-1e9,-1e9
 for _,g in ipairs(ghosts)do
  local number=g.tags.test_number;local tags=g.tags;local _,e=g.revive();assert(e,"revive failed")
  f.factory_entities[#f.factory_entities+1]=e
  if e.type=="heat-pipe"then f.factory_heat_pipes[#f.factory_heat_pipes+1]=e end
  if tags["aether-architect-heat"] then heat_ports[#heat_ports+1]={entity=e,port=tags["aether-architect-heat"]} end
  if tags["aether-architect-supplies"] then annotated[#annotated+1]={entity=e,ports=tags["aether-architect-supplies"]}end
  if tags.test_drain then f.waste=e end
  if tags["aether-architect-waste-export"] then f.waste_ports[#f.waste_ports+1]=e end
  if tags["aether-architect-item-export"] then
   local name=tags["aether-architect-item-export"]
   f.item_exports[name]=f.item_exports[name] or {}
   f.item_exports[name][#f.item_exports[name]+1]=e
  end
  if tags["aether-architect-fluid-export"]==c.target then
   assert(not f.export,"duplicate fluid export")
   f.export=e
  end
  counts[e.name]=(counts[e.name]or 0)+1
  assert(not e.name:find("infinity"),"cheat entity in prototype")
  local b=e.bounding_box;xmin=math.min(xmin,b.left_top.x);ymin=math.min(ymin,b.left_top.y);xmax=math.max(xmax,b.right_bottom.x);ymax=math.max(ymax,b.right_bottom.y)
  if e.type=="transport-belt"then belts=belts+1 end
  if e.type=="underground-belt"then underground=underground+1 end
  if e.type=="assembling-machine"or e.type=="furnace"then f.machines[#f.machines+1]=e end
  if raw[number]then f.feeds[#f.feeds+1]={entity=e,name=raw[number]}end
 end
 local turns=0
 if c.spec.machines then assert(#f.machines==c.spec.machines,"unexpected placed machine count") end
 for _,e in ipairs(f.factory_entities)do
  if e.type=="transport-belt" and e.belt_shape~="straight" then turns=turns+1 end
 end
 if c.spec.kind=="fluid" then
  assert(f.export,"missing fluid export")
  if c.spec.multiple_sources then assert(#f.machines>=2,"expected multiple fluid sources") end
  local x,y=f.export.position.x,f.export.position.y
  local pump={name="pump",position={x,y-1.5},direction=defines.direction.north,force=force}
  local tank={name="storage-tank",position={x-1,y-4},force=force}
  assert(s.can_place_entity(pump) and s.can_place_entity(tank),"blocked fluid export approach")
  f.export_pump=assert(s.create_entity(pump))
  f.fluid_output=assert(s.create_entity(tank))
  assert(s.create_entity{name="small-electric-pole",position={x+1,y-2},force=force})
  f.output_blocked_ticks=0
  f.output_blocked_longest=0
  f.output_blocked_runs={}
 end
 -- Fluid networks are fed only at external raw-fluid pipes, never directly into machines.
 for _,entry in ipairs(built.plan.pipe_sinks or {})do
  if c.args.result.missing["fluid/"..entry.fluid]then error("external fluid counted as internal sink")end
 end
 f.fluidpipes={}
 local vector={[defines.direction.east]={1,0},[defines.direction.west]={-1,0},[defines.direction.north]={0,-1},[defines.direction.south]={0,1}}
 local seen={};local ports={}
 for _,entry in ipairs(annotated)do
  local first=entry.ports[1];local v=assert(vector[first.direction]);local upstream=entry.entity
  for distance=1,2 do
   local pos={entry.entity.position.x-v[1]*distance,entry.entity.position.y-v[2]*distance}
   local name=first.type=="fluid"and"pipe"or built.belt_set.belt
   assert(s.can_place_entity{name=name,position=pos,direction=first.direction,force=force},"blocked external approach: "..first.name)
   upstream=assert(s.create_entity{name=name,position=pos,direction=first.direction,force=force})
  end
  local names={}
  for _,port in ipairs(entry.ports)do
   names[#names+1]=port.name;seen[port.type.."/"..port.name]=true
   local pos={entry.entity.position.x+port.display.x-port.x,entry.entity.position.y+port.display.y-port.y}
   local panel=assert(s.find_entity("display-panel",pos),"missing external display")
   assert(panel.display_panel_icon.name==port.name and (panel.display_panel_icon.type or "item")==port.type,"wrong resource icon")
    -- Detailed geometry and closest safe fallback are checked by the short
    -- regression; this production test still verifies the port's own label.
   local pv=assert(vector[port.direction])
   local ox,oy=-pv[1],-pv[2]
   local dx,dy=panel.position.x-entry.entity.position.x,panel.position.y-entry.entity.position.y
   local along=dx*ox+dy*oy
   local across=math.abs(dx*oy-dy*ox)
    assert(across>=1 and ((along==0 and across==1) or port.display.fallback==true),
      "external display geometry not recorded: "..port.name)
   ports[#ports+1]={type=port.type,name=port.name,rate=port.rate,direction=port.direction,position=entry.entity.position,
    offset=port.display.fallback}
  end
  if first.type=="fluid"then f.fluidpipes[#f.fluidpipes+1]={entity=upstream,name=first.name,
   amount=c.spec.fluid_feed_per_tick and c.spec.fluid_feed_per_tick[first.name]}
  else
   f.feeds[#f.feeds+1]={entity=upstream,names=names,name=names[1],
    interval=c.spec.feed_interval and c.spec.feed_interval[names[1]]}
  end
 end
 local missing_inputs={}
 for name in pairs(c.args.result.missing)do
  if not seen[name] then missing_inputs[#missing_inputs+1]=name end
 end
 table.sort(missing_inputs)
 f.ports=ports
 -- One generator per disconnected pole network exposes missing coverage on consumers.
 local powered={};local grids={}
 for _,pole in pairs(s.find_entities_filtered{type="electric-pole"})do
  local network=pole.electric_network_id;grids[network]=true
  if not powered[network]then
   for dx=-2,2 do
    if powered[network]then break end
    for dy=-2,2 do
     local pos={pole.position.x+dx,pole.position.y+dy}
     if s.can_place_entity{name="electric-energy-interface",position=pos,force=force}then
      local power=s.create_entity{name="electric-energy-interface",position=pos,force=force}
      power.power_production=1e9;power.electric_buffer_size=1e9;powered[network]=true;break
     end
    end
   end
  end
 end
 for network in pairs(grids)do assert(powered[network],"cannot power native pole network")end
 -- An internal pickup can be a dead end too. Drain only the tagged outlets.
 local unmarked={}
 for _,t in ipairs(c.args.targets)do
  if t.kind=="item" and not f.item_exports[t.name] then unmarked[#unmarked+1]=t.name end
 end
 local row={name=c.name,target=c.target,requested=c.rate,mode=c.mode,layout_width=built.w,layout_height=built.h,objects=#entities,machines=#f.machines,area=(xmax-xmin)*(ymax-ymin),width=xmax-xmin,height=ymax-ymin,belts=belts,underground_endpoints=underground,counts=counts,raw=c.args.result.missing,steps=c.args.result.steps,blueprint_export_import=true,supply_points=#f.feeds,fluid_supply_points=#f.fluidpipes,ports=f.ports,compact=built.compact,routes=built.routes,pipes=built.pipes,target_rates=built.plan.target_rates}
 row.waste_supply_points=#f.waste_ports
 row.item_export_points=#(built.plan.item_exports or {})
 row.unmarked_outputs=unmarked
 row.belt_turns=turns
 f.adjacent=c.spec.adjacent
 row.offset_labels=0
 for _,port in ipairs(f.ports)do
  if port.offset then row.offset_labels=row.offset_labels+1 end
 end
 row.missing_inputs=missing_inputs
 row.external_connections=row.supply_points+row.fluid_supply_points+
  row.item_export_points+row.waste_supply_points+(f.export and 1 or 0)+#heat_ports
 if c.spec.segments then
  row.segments,row.total_goal=c.spec.segments,c.spec[3]
  local target=assert(row.target_rates["item/"..c.target])
  assert(target.expected and math.abs(target.expected*60/c.rate-1)<=0.05,"segment estimate outside tolerance")
  assert(row.item_export_points>0,"segment has no marked product outlet")
 end
 assert(#f.waste_ports==#(built.plan.waste_ports or {}),"blueprint lost a waste export")
 if #f.waste_ports>0 then row.waste_collected={} end
 if planet_name then
  row.surface=s.name
  if drain then
   assert(f.waste and not next(f.waste.belt_neighbours.outputs),"blueprint lost the waste outlet")
   row.waste_collected={}
  end
  local wanted={}
  for _,step in ipairs(row.steps)do wanted[step.recipe]=step end
  for recipe,machine in pairs(c.spec.expected or {})do
   assert(wanted[recipe] and wanted[recipe].machine==machine,"unexpected selection: "..recipe)
  end
  for _,machine in ipairs(f.machines)do
   local recipe=machine.get_recipe()
   if machine.type~="furnace" then
    assert(recipe and wanted[recipe.name] and wanted[recipe.name].machine==machine.name,
     "blueprint lost or changed a recipe: "..machine.name)
   end
  end
  if planet_name=="aquilo"then
   local pickups={}
   for _,e in ipairs(f.factory_entities)do
    if e.type=="inserter" then
     local pos=e.pickup_position
     pickups[math.floor(pos.x)..":"..math.floor(pos.y)]=true
    end
   end
   for _,e in ipairs(f.factory_entities)do
    if (e.type=="transport-belt" or (e.type=="underground-belt" and e.belt_to_ground_type=="output"))
      and not next(e.belt_neighbours.outputs) then
     local pos=e.position
     local v=vector[e.direction]
     if v and not pickups[math.floor(pos.x)..":"..math.floor(pos.y)] then
      assert(#s.find_entities_filtered{position={pos.x+v[1],pos.y+v[2]},type="heat-pipe"}==0,
        "heat pipe blocks a belt outlet")
     end
    end
   end
   row.output_approaches_clear=true
   for _,machine in ipairs(f.machines)do if machine.frozen then row.frozen_before_heating=true end end
   assert(row.frozen_before_heating,"Aquilo fixture did not exercise freezing")
   assert(built.plan.heat and #heat_ports==#built.plan.heat.ports and #heat_ports>0,"missing heat ports")
   row.heat=built.plan.heat
   row.heat.measured={}
   row.heat.source="heating-tower"
   connect_heat(f,heat_ports)
  elseif planet_name=="fulgora"then
   assert(s.create_entity{name="lightning-collector",position={xmin-7,(ymin+ymax)/2},force=force})
   assert(s.create_entity{name="lightning-collector",position={xmax+7,(ymin+ymax)/2},force=force})
  end
 end
 row.routing_work=route_work;row.generation_profile=c.prof and tostring(c.prof) or nil;row.prefs=c.args.prefs
 row.failed_placements=built.plan.failed
 if c.spec.effects then row.surface_effect=s.global_effect end
 local check_args={surface=c.args.stamp_surface,plan_surface=c.args.plan_surface,force=force,built=built,result=c.args.result,targets=c.args.targets,real=true,u=Compact.LANE_U,ins_ips=built.ins_ips,long_ips=built.long_ips}
 local verdict=Verify.check(check_args)
 row.verification=Verify.digest(verdict)
 row.fluid_verification=verdict.groups.fluids
 row.routing_issues=built.plan.routing_issues
 if c.spec.inputs and built.compact and built.compact.winner=="compact" then
  local ref=built.compact
  assert(ref.area_percent==100*built.w*built.h/(ref.classic_w*ref.classic_h))
  for _,other in ipairs(report.scenarios)do
   if other.name==c.spec[1].."-classic" then
    assert(ref.classic_w==other.layout_width and ref.classic_h==other.layout_height,"Classic bounds mismatch")
   end
  end
 end
 if c.spec.extended then
  assert(not (built.compact and built.compact.bug), built.compact and built.compact.bug)
  for index, feed in pairs(built.plan.extended_feeds or {}) do
   if row.steps[index].item=="item/"..row.target then row.extended=feed.supported end
  end
  assert(row.extended==c.spec.extended,"multi-ingredient row did not assign every feed")
 end
 if row.heat then
  assert(verdict.groups.heat.pass,"thermal verifier rejected built network")
  local port=row.heat.ports[1]
  assert(c.args.stamp_surface.find_entity(port.name,{port.x+.5,port.y+.5})).destroy()
  local missing=Verify.check(check_args)
  assert(not missing.ok and missing.groups.heat.issue:find("Missing heat port",1,true),
   "thermal verifier accepted a removed inlet")
  row.heat.removed_inlet_rejected=true
 else
  assert(not counts["heat-pipe"] and not verdict.groups.heat,"heat design on a warm surface")
 end
 if planet_name and not verdict.groups.belts.pass then row.belt_diagnostics=verdict.groups.belts end
 if c.spec.kind~="fluid" and c.spec.waste_product and c.mode=="classic" and verdict.groups.feeds.pass then
  local item=c.spec.waste_product
  local filtered=false
  for _,e in pairs(c.args.stamp_surface.find_entities_filtered{area=built.area,type="inserter"})do
   for _,source in ipairs(c.args.stamp_surface.find_entities_filtered{position=e.pickup_position,type="assembling-machine"})do
    for _,product in ipairs(source.get_recipe().products)do
     if product.type=="item" and product.name==item then
      e.set_filter(1,{name=c.target})
      e.use_filters=true
      filtered=true
     end
    end
   end
  end
  assert(filtered,"no co-product outlet to obstruct")
  local feeds=Verify.check(check_args).groups.feeds
  for _,detail in ipairs(feeds.no_output_at)do if detail.item==item then row.blocked_output_diagnostic=true end end
  assert(row.blocked_output_diagnostic,"missing diagnosis for filtered-out co-product")
 end
 f.row=row;report.scenarios[#report.scenarios+1]=row;fixtures[#fixtures+1]=f;c.inv.destroy();game.delete_surface(c.args.stamp_surface);write()
 if c.spec.monitor then
  for _,name in ipairs({"jelly","yumako-mash","bioflux"})do
   assert(not raw["item/"..name],"intermediate supplied externally: "..name)
  end
  f.monitor={}
  row.flow={}
  local fuel_by_recipe={}
  for _,step in ipairs(row.steps)do
   if step.fuel then fuel_by_recipe[step.recipe]=step.fuel.name end
  end
  for i,e in ipairs(f.machines)do
   local recipe=e.get_recipe().name
   local sample={recipe=recipe,position=e.position,fuel=fuel_by_recipe[recipe],
    fuel_samples={0,0,0,0,0},cycles={0,0,0,0,0},full_output_longest_seconds=0}
   f.monitor[i]={sample=sample,full_output_run=0};row.flow[i]=sample
  end
 end
end
script.on_event(defines.events.on_tick,function(ev)
 if done then return end
 local ok,err=xpcall(function()
 if not force then
  local major,minor,patch=script.active_mods.base:match("^(%d+)%.(%d+)%.(%d+)$")
  assert(major=="2" and minor=="1" and tonumber(patch)>=24,"requires Factorio 2.1.24 or later in the 2.1 series")
  force=game.create_force("next-test");force.research_all_technologies()
  local probe={plan_surface=game.surfaces.nauvis,force=force,targets={{kind="item",name="automation-science-pack",rate=45}},prefs={unit="min",external={["item/iron-plate"]=true}}}
  local external=P.solve(probe);assert(external.missing["item/iron-plate"]>0,"external selection ignored")
  for _,step in ipairs(external.steps)do assert(step.recipe~="iron-plate","external ingredient produced internally")end
  probe.prefs.external={};local internal=P.solve(probe);assert(not internal.missing["item/iron-plate"],"internal selection ignored")
  local locked=game.create_force("locked-test");probe.force=locked;probe.targets={{kind="item",name="production-science-pack",rate=45}}
  local locked_result,locked_error=P.solve(probe)
  if planet_name then assert(not locked_result and locked_error=="target-unavailable","locked target was accepted")end
  for _,step in ipairs(locked_result and locked_result.steps or {})do
   assert(locked.recipes[step.recipe].enabled,"locked recipe selected")
  end
  report.selection_checks=true
  for _,t in pairs(force.technologies)do for _,e in pairs(t.prototype.effects)do if e.type=="change-recipe-productivity"then t.researched=false;break end end end
  if planet_name then
   assert(script.active_mods["space-age"]==script.active_mods.base,"Space Age version must match the engine")
   -- Keep enemy raids from interrupting isolated throughput measurements.
   force.set_cease_fire(game.forces.enemy,true)
   game.forces.enemy.set_cease_fire(force,true)
   local planet=assert(game.planets[planet_name])
   planet_surface=planet.surface or assert(planet.create_surface())
   assert(planet_surface.planet.name==planet_name)
   local properties={}
   for name in pairs(prototypes.surface_property)do
    local value=planet_surface.get_property(name)
    assert(value==planet.prototype.surface_properties[name] or planet.prototype.surface_properties[name]==nil,
     "planet property was modified: "..name)
    properties[name]=value
   end
   report.planet={name=planet_name,surface=planet_surface.name,properties=properties}
  end
 end
 if not report.fluid_isolation then
  if not isolation then isolation=isolated_ports()
  elseif game.tick>isolation.tick then
   local a,b=isolation.sources[1],isolation.sources[2]
   assert(a.entity.get_fluid_segment_id(1)~=b.entity.get_fluid_segment_id(1),"external fluid networks merged")
   assert(a.entity.insert_fluid{name=a.name,amount=100}==100)
   assert(b.entity.insert_fluid{name=b.name,amount=100}==100)
   assert(a.entity.get_fluid_segment_fluid(1).name==a.name and b.entity.get_fluid_segment_fluid(1).name==b.name)
   report.fluid_isolation={passed=true,underground_fallback=true};game.delete_surface(isolation.surface);isolation=nil
  end
 end
 if index<=case_count and (not planet_name or not fixtures[#fixtures] or fixtures[#fixtures].finished) then
  if not current then
   local spec=specs[math.floor((index-1)/#modes)+1];local mode=modes[(index-1)%#modes+1]
   local args={plan_surface=planet_surface or game.surfaces.nauvis,force=force,origin={x=0,y=0},keep=true,trace=true,mode=mode,targets={{kind="item",name=spec[2],rate=spec[3]}},prefs={unit="min",belt="transport-belt",inserter="fast-inserter",surplus="off",external={["item/iron-plate"]=true,["item/copper-plate"]=true,["item/steel-plate"]=true,["item/stone-brick"]=true,["item/plastic-bar"]=true,["fluid/water"]=true}}}
   if spec.inputs then args.prefs.external={} end
   if spec.effects then
    args.plan_surface=game.create_surface(spec[1].."-"..mode.."-plan")
    args.plan_surface.global_effect=spec.effects
   end
   for _,name in ipairs(spec.inputs or spec.external or {})do args.prefs.external[name]=true end
   args.targets[1].kind=spec.kind or "item"
   args.prefs.belt=spec.belt or args.prefs.belt
   if spec[1]=="cable-default" or spec.inserter then args.prefs.inserter=spec.inserter end
   args.prefs.recipe_for=spec.recipe_for
   args.prefs.machine_for=spec.machine_for
   args.prefs.segments=spec.segments
   args.prefs.surplus=spec.surplus or args.prefs.surplus
   if spec.coproduct then
    args.targets[#args.targets+1]=spec.coproduct
    args.prefs.external["item/"..spec.coproduct.name]=nil
   end
   if spec.blocked then
    local result=remote.call("aether-architect","solve",args)
    local reason,detail=result.error,result.detail
    args.targets[#args.targets+1]={kind="item",name="iron-gear-wheel",rate=12}
    args.stamp_surface=game.create_surface(spec[1].."-"..mode.."-lab")
    local mixed=remote.call("aether-architect","build",args)
    local row={name=spec[1].."-"..mode,mode=mode,surface=planet_name,target=spec[2],
     outcome="expected_refusal",error=reason,build_error=mixed.error,detail=detail,
     ok=reason=="target-surface-conditions" and mixed.error==reason
     and detail.property==spec.blocked and detail.machine==spec.machine
     and detail.value==planet_surface.get_property(spec.blocked)
     and ((detail.min and detail.value<detail.min) or (detail.max and detail.value>detail.max)) or false}
    report.scenarios[#report.scenarios+1]=row
    index=index+1;write();return
   end
   args.stamp_surface=surface(spec[1].."-"..mode.."-lab")
    if spec[1]=="rails"then args.prefs.external["item/iron-stick"]=true end
    if spec[1]=="battery-chain"then
     args.prefs.recipe_for={["fluid/sulfuric-acid"]="sulfuric-acid"}
    end
    if spec[1]=="casting"then
     args.prefs.external["item/iron-plate"]=nil
     args.prefs.recipe_for={["item/iron-plate"]="casting-iron",["fluid/molten-iron"]="iron-ore-melting"}
    end
    if spec[1]=="superconductor"then
     args.prefs.external["fluid/light-oil"]=true
     args.prefs.recipe_for={["fluid/holmium-solution"]="holmium-solution"}
    end
    if spec[1]=="god-module"then
     local version=assert(script.active_mods["god-module"],"God Module mod is missing")
     local simplified=settings.startup["god-module-easier-craft"].value
     assert(not simplified,"God Module uses the simplified recipes")
     report.god_module={version=version,easier_craft=simplified}
    end
   local wait=helpers.create_profiler()
   route_work={builds=0,passes=0,reused=0,expansions=0}
   local result,reason=P.solve(args)
   assert(result and not result.unconverged,reason or "solver did not converge");args.result=result
   if spec.coproduct and spec.coproduct.name=="stone-brick" then
    assert(not result.missing["item/stone"],"co-product was replaced by imported stone")
   end
   local inv=game.create_inventory(1);inv[1].set_stack("blueprint");args.blueprint=inv[1]
   current={wait=wait,args=args,inv=inv,bp=inv[1],target=spec[2],rate=spec[3]/(spec.segments or 1),name=spec[1].."-"..mode,mode=mode,prof=not queued and helpers.create_profiler(true) or nil,spec=spec}
   if queued then
    current.job_id=assert(Jobs.start{owner="supply_test",args=args,profile=current.name,blueprint_out=true})
   elseif mode=="compact"then
    current.job=Compact.job_new(args);current.job.sliced=true
   elseif staged_classic then
    current.build=P.build_begin(args,nil);args.fast=true;args.deact={}
   end
   log("NEXT_BEGIN "..current.name)
  end
  local c=current;local b
  if queued then
   Jobs.on_tick(ev)
   assert(not c.error,c.error)
   b=c.built
   assert(b or Jobs.get(c.job_id),"generation job exited without a result")
  else
   local phase=c.job and (c.job.phase.."/"..(c.job.ev and c.job.ev.bs and c.job.ev.bs.stage or ""))
     or (c.build and c.build.stage or "classic")
   log("NEXT_SLICE_BEGIN "..c.name.." "..phase)
   local slice=helpers.create_profiler()
   if c.job then b=Compact.job_step(c.job,c.args,P)
   elseif c.build then b=P.build_step(c.args,c.build,Jobs.CLASSIC_BUDGET)
   else b=P.build(c.args)end
   slice.stop();c.prof.add(slice);log({"", "NEXT_SLICE ",c.name," ",phase," ",slice})
  end
    if b then
     if not queued then c.wait.stop() end
     log({"","NEXT_WAIT ",c.name," ",c.wait})
     for _,e in ipairs(c.args.deact or {}) do if e.valid then e.disabled_by_script=false end end
     if b.routes and b.routes.passive then assert(b.routes.total==b.routes.routed+#b.routes.unrouted,"inconsistent route count") end
     finish(c,b);log("NEXT_END "..c.name);current=nil;index=index+1
    end
 end
 for _,f in ipairs(fixtures)do if not f.finished then
  local elapsed=ev.tick-f.started
  for _,entry in ipairs(f.heat_ports or {})do
   if entry.tower.temperature<math.max(250,entry.port.temperature+130) and entry.tower.get_fuel_inventory().is_empty() then
    entry.added=entry.added+entry.tower.insert{name=fuel_name,count=1}
   end
  end
  if f.heat_ports and elapsed>=warmup then
   if elapsed%60==0 then
    for _,entity in ipairs(f.factory_entities)do
     if entity.frozen then f.thermal_failure={name=entity.name,position=entity.position,tick=elapsed};break end
    end
   end
   if (elapsed-warmup) % (window/5)==0 then
    local energy,stored,min_pipe,min_port=heating_stats(f)
    if f.last_energy then
     local sample={min_pipe_c=min_pipe,min_inlet_c=min_port,
      watts=(energy-f.last_energy-stored+f.last_stored)*300/window}
     f.row.heat.measured[#f.row.heat.measured+1]=sample
    end
    f.last_energy,f.last_stored=energy,stored
   end
  end
  if f.monitor and elapsed>=warmup and elapsed%60==0 then
   local sample_index=math.ceil((elapsed-warmup)/(window/5))
   for i,e in ipairs(f.machines)do
    local measurement=f.monitor[i]
    local sample=measurement.sample
    if sample_index>0 then
     sample.cycles[sample_index]=sample.cycles[sample_index]+e.products_finished-measurement.previous_cycles
     if sample.fuel and e.get_fuel_inventory().get_item_count(sample.fuel)>0 then
      sample.fuel_samples[sample_index]=sample.fuel_samples[sample_index]+1
     end
     if e.status==defines.entity_status.full_output then
      measurement.full_output_run=measurement.full_output_run+1
      sample.full_output_longest_seconds=math.max(sample.full_output_longest_seconds,measurement.full_output_run)
     else measurement.full_output_run=0 end
    end
    measurement.previous_cycles=e.products_finished
   end
  end
  for _,feed in ipairs(f.feeds)do
   local e=feed.entity
   if e.type=="container"then e.insert{name=feed.name,count=100}
   elseif feed.interval then
    if elapsed%feed.interval==0 then e.get_transport_line(1).insert_at_back{name=feed.name,count=1} end
   else for lane=1,2 do e.get_transport_line(lane).insert_at_back{name=feed.names and (feed.names[lane]or feed.names[1])or feed.name,count=1}end end
  end
  for _,feed in ipairs(f.fluidpipes)do
   if not f.heat_ports or not feed.entity.frozen then
    feed.entity.insert_fluid{name=feed.name,amount=feed.amount or 1000}
   end
  end
  if f.waste and (f.fluid_output or elapsed%60==0) then
   for lane=1,2 do
    local line=f.waste.get_transport_line(lane)
    for _,stack in pairs(line.get_contents())do
     local removed=line.remove_item(stack)
     if elapsed>warmup then
      local waste=f.row.waste_collected
      waste[stack.name]=(waste[stack.name]or 0)+removed
     end
    end
   end
  end
  if elapsed%60==0 then
   for _,outlet in ipairs(f.waste_ports)do for lane=1,2 do
    local line=outlet.get_transport_line(lane)
    for _,stack in pairs(line.get_contents())do
     assert(stack.name~=f.row.target and (not f.coproduct or stack.name~=f.coproduct.name),
      "requested product at the waste outlet: "..stack.name)
     local removed=line.remove_item(stack)
     if elapsed>warmup then
      local waste=f.row.waste_collected
      waste[stack.name]=(waste[stack.name]or 0)+removed
     end
    end
   end end
  end
  local count=0
  if f.fluid_output then
   local removed=f.fluid_output.remove_fluid(1,1000)
   if removed then
    assert(removed.name==f.row.target,"wrong fluid at export")
    count=removed.amount
   end
   if elapsed>warmup then
    for i,machine in ipairs(f.machines)do
     if machine.status==defines.entity_status.full_output then
      f.output_blocked_ticks=f.output_blocked_ticks+1
      local run=(f.output_blocked_runs[i]or 0)+1
      f.output_blocked_runs[i]=run
      f.output_blocked_longest=math.max(f.output_blocked_longest,run)
     else f.output_blocked_runs[i]=0 end
    end
   end
  else
   for _,e in ipairs(f.item_exports[f.row.target] or {})do for lane=1,e.get_max_transport_line_index()do count=count+e.get_transport_line(lane).remove_item{name=f.row.target,count=100}end end
  end
  if elapsed>warmup then
   f.delivered=f.delivered+count
   local sample=math.ceil((elapsed-warmup)/(window/5))
   f.samples[sample]=(f.samples[sample] or 0)+count
  end
  if f.coproduct then
   for _,e in ipairs(f.item_exports[f.coproduct.name] or {})do for lane=1,e.get_max_transport_line_index()do
    local removed=e.get_transport_line(lane).remove_item{name=f.coproduct.name,count=100}
    if elapsed>warmup then f.coproduct_count=(f.coproduct_count or 0)+removed end
   end end
  end
  local stats=force.get_item_production_statistics(f.surface)
  local target_stats=f.fluid_output and force.get_fluid_production_statistics(f.surface) or stats
   if elapsed==warmup then
    f.produced_before=target_stats.get_input_count(f.row.target);f.before={};f.step_before={};f.fluid_before={}
    local fluids=force.get_fluid_production_statistics(f.surface)
    f.raw_before={}
    for key in pairs(f.row.raw)do
     local kind,name=key:match("^(%w+)/(.+)$")
     f.raw_before[key]=(kind=="fluid" and fluids or stats).get_output_count(name)
    end
    for _,step in ipairs(f.row.steps)do
     local kind,name=step.item:match("^(%w+)/(.+)$")
     if kind=="item"then f.step_before[name]=stats.get_input_count(name) end
     if kind=="fluid"then f.fluid_before[name]=fluids.get_input_count(name) end
    end
    for i,e in ipairs(f.machines)do f.before[i]=e.products_finished end
   end
  if elapsed==warmup+window then
    f.finished=true;local row=f.row;row.warmup_ticks=warmup;row.measurement_ticks=window;row.delivered_per_minute=f.delivered*3600/window;row.produced_per_minute=(target_stats.get_input_count(row.target)-f.produced_before)*3600/window
    row.delivered_per_minute_samples={}
    for i,n in ipairs(f.samples) do row.delivered_per_minute_samples[i]=n*18000/window end
    row.item_production={};for item,before in pairs(f.step_before)do row.item_production[item]=(stats.get_input_count(item)-before)*3600/window end
    local fluids=force.get_fluid_production_statistics(f.surface)
    row.raw_consumed_per_minute={}
    for key,before in pairs(f.raw_before)do
     local kind,name=key:match("^(%w+)/(.+)$")
     row.raw_consumed_per_minute[key]=((kind=="fluid" and fluids or stats).get_output_count(name)-before)*3600/window
    end
    row.fluid_production={}
    for fluid,before in pairs(f.fluid_before)do row.fluid_production[fluid]=(fluids.get_input_count(fluid)-before)*3600/window end
   row.consumers={};row.fluid_mismatch_count=0;local active=true
   local export_segment=f.export and f.export.get_fluid_segment_id(1)
   if planet_name=="aquilo"then
    row.frozen_entities={}
    for _,e in pairs(f.surface.find_entities_filtered{force=force})do
     if e.frozen then row.frozen_entities[#row.frozen_entities+1]={name=e.name,position=e.position} end
    end
   end
    for i,e in ipairs(f.machines)do
     local n=e.products_finished-f.before[i];active=active and e.energy>0 and (not f.fluid_output or n>0)
     local recipe=e.get_recipe();local stock={};local inv=e.get_inventory(defines.inventory.crafter_input)
     if recipe and inv then for _,ing in ipairs(recipe.ingredients)do
      if ing.type=="item"then stock[ing.name]=inv.get_item_count(ing.name) end
     end end
     local fuel=planet_name and e.get_fuel_inventory()
     local fuel_stock=fuel and fuel.get_contents() or nil
     local fluid_boxes={}
     for j=1,e.fluids_count do
      local filter=e.get_fluid_filter(j)
      if filter then
       local box={name=filter.name,storage=e.get_fluid(j),connections={}}
       local reaches_export=false
       for _,conn in ipairs(e.get_fluid_box_pipe_connections(j)or {})do
        local target=conn.target
        local storage=conn.target_fluidbox_index or 1
        if target and target.has_fluid_segment(storage)then
         local fluid=target.get_fluid_segment_fluid(storage)
         local segment=target.get_fluid_segment_id(storage)
         if export_segment and segment==export_segment then reaches_export=true end
         if f.fluid_before[filter.name]~=nil and fluid and fluid.name~=filter.name then
          row.fluid_mismatch_count=row.fluid_mismatch_count+1
         end
         box.connections[#box.connections+1]={position=target.position,
          segment=segment,fluid=fluid and fluid.name}
        end
       end
       if export_segment and filter.name==row.target then active=active and reaches_export end
       fluid_boxes[#fluid_boxes+1]=box
      end
     end
     local output=f.fluid_output and e.get_output_inventory()
     row.consumers[#row.consumers+1]={recipe=recipe and recipe.name,finished=n,powered=e.energy>0,status=e.status,stock=stock,fuel_stock=fuel_stock,output_stock=output and output.get_contents() or nil,position=e.position,productivity=e.productivity_bonus,fluid_boxes=fluid_boxes}
    end
   local lower=row.requested*(accuracy and 0.95 or 1)
   row.ok=active and (not f.adjacent or row.offset_labels==0) and row.delivered_per_minute>=lower
     and (not accuracy or row.delivered_per_minute<=row.requested*1.05)
   if f.fluid_output then
    row.target_type="fluid"
    row.output_blocked_ticks=f.output_blocked_ticks
    row.output_blocked_longest=f.output_blocked_longest
    row.ok=row.ok and f.output_blocked_longest<60
   end
   if f.waste_product then row.ok=row.ok and ((row.waste_collected or {})[f.waste_product] or 0)>0 end
   if f.monitor then row.ok=row.ok and ((row.waste_collected or {}).spoilage or 0)>0 end
   for _,flow in ipairs(row.flow or {})do
    row.ok=row.ok and flow.full_output_longest_seconds<window/300
    for i,cycles in ipairs(flow.cycles)do
     row.ok=row.ok and cycles>0 and (not flow.fuel or flow.fuel_samples[i]>0)
    end
   end
   if f.coproduct then
    row.coproduct=f.coproduct
    row.coproduct_per_minute=(f.coproduct_count or 0)*3600/window
    row.ok=row.ok and row.coproduct_per_minute>=f.coproduct.rate*(accuracy and 0.95 or 1)
     and (not accuracy or row.coproduct_per_minute<=f.coproduct.rate*1.05)
   end
   local pass=row.verification.pass
   row.ok=row.ok and #row.missing_inputs==0 and #row.unmarked_outputs==0 and pass.plan and pass.route and pass.belts and pass.feeds
    and pass.geometry and pass.power and pass.fluids and row.fluid_mismatch_count==0
   if accuracy then
    local quantum=1
    for _,step in ipairs(row.steps)do
     local recipe=prototypes.recipe[step.recipe]
     for _,product in ipairs(recipe and recipe.products or {})do
      if product.name==row.target and product.type==(f.fluid_output and "fluid" or "item") then
       local batch=(product.amount_max or product.amount or 1)*(1+math.ceil(step.productivity or 0))
       quantum=math.max(quantum,batch)
      end
     end
    end
    row.sample_count_tolerance=quantum
   elseif planet_name then
    local minimum=math.floor(lower*window/18000)
    for _,sample in ipairs(f.samples)do row.ok=row.ok and sample>=minimum end
   end
   if f.heat_ports then
    row.heat.frozen_during_measurement=f.thermal_failure
    row.ok=row.ok and not f.thermal_failure and #row.frozen_entities==0
      and row.verification.ok and #row.heat.measured==5
    for _,sample in ipairs(row.heat.measured)do row.ok=row.ok and sample.min_pipe_c>=30 and sample.watts>0 end
   end
   if row.name=="battery-chain-"..row.mode then
    local minimum=math.floor(lower*window/18000)
    for _,sample in ipairs(f.samples)do row.ok=row.ok and sample>=minimum end
    row.ok=row.ok and row.verification.ok and row.fluid_mismatch_count==0
   end
   write()
  end
 end end
 if index>case_count then local complete=true;for _,f in ipairs(fixtures)do complete=complete and f.finished end
  if complete then report.status="passed";for _,row in ipairs(report.scenarios)do if not row.ok then report.status="failed"end end;done=true;write()end
 end
 end,debug.traceback)
 if not ok then report.status="error";report.error=err;done=true;write();log(err)end
end)
