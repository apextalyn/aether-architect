local P=require("__MOD__/scripts/pipeline")
local Compact=require("__MOD__/scripts/compact")
local Verify=require("__MOD__/scripts/verify")
local staged_classic=false
local Jobs=staged_classic and require("__MOD__/scripts/jobs")
local replay=false
local original=script.active_mods["autoprint-fixed"]~=nil
local Supply;if not original then Supply=require("__MOD__/scripts/supply")end
local isolation
local specs={{"military","military-science-pack",45},{"production","production-science-pack",45},{"circuits","advanced-circuit",60},{"chemical","chemical-science-pack",45},{"chemical100","chemical-science-pack",100},{"battery250","battery",250},{"accumulator250","accumulator",250},{"rails","rail",240},{"iron","iron-plate",1800},{"battery-chain","battery",250},{"chemical-capacity","chemical-science-pack",220}}
local report={status="running",engine=script.active_mods.base,original=original,scenarios={}}
local current,force,index,fixtures,done=nil,nil,1,{},false
local warmup,window=72000,36000
local function write()helpers.write_file("supply-acceptance.json",helpers.table_to_json(report),false)end
local function surface(name)
 local s=game.create_surface(name,{default_enable_all_autoplace_controls=false});s.request_to_generate_chunks({0,0},10);s.force_generate_chunk_requests()
 local tiles={};for x=-16,350 do for y=-16,400 do tiles[#tiles+1]={name="landfill",position={x,y}}end end;s.set_tiles(tiles);return s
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
local function connect_fluids(f)
 local connectors={}
 for _,machine in ipairs(f.machines)do
  for i=1,machine.fluids_count do
   local filter=machine.get_fluid_filter(i)
   if filter and f.raw["fluid/"..filter.name]then
    connectors[#connectors+1]={name=filter.name,ports=machine.get_fluid_box_pipe_connections(i)or {}}
   end
  end
 end
 -- Connecting a pipe can renumber fluid storages: snapshot all connectors first.
 local supplied={}
 for _,connector in ipairs(connectors)do
  for _,port in ipairs(connector.ports)do
   local pipe=port.target
   if not pipe and f.surface.can_place_entity{name="pipe",position=port.target_position,force=force}then
    pipe=f.surface.create_entity{name="pipe",position=port.target_position,force=force}
   end
   if pipe and (pipe.type=="pipe"or pipe.type=="pipe-to-ground")then
    f.fluidpipes[#f.fluidpipes+1]={entity=pipe,name=connector.name};supplied[connector.name]=true;break
   end
  end
 end
 f.row.unconnectable_fluids={}
 for _,name in ipairs(f.fluidnames)do
  if not supplied[name]then f.row.unconnectable_fluids[#f.row.unconnectable_fluids+1]=name end
 end
 f.row.fluid_supply_points=#f.fluidpipes;f.fluids_connected=true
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
 for _,e in ipairs(entities)do bp.set_blueprint_entity_tag(e.entity_number,"test_number",e.entity_number)end
 local s=surface(c.name.."-portable");local ghosts=bp.build_blueprint{surface=s,force=force,position={0,0},build_mode=defines.build_mode.forced}
 assert(#ghosts==#entities,"blueprint placement count")
 local f={surface=s,machines={},feeds={},outputs={},started=game.tick,delivered=0,produced_before=0,samples={}}
 local annotated={}
 local counts={};local belts,underground=0,0;local xmin,ymin,xmax,ymax=1e9,1e9,-1e9,-1e9
 for _,g in ipairs(ghosts)do
  local number=g.tags.test_number;local tags=g.tags;local _,e=g.revive();assert(e,"revive failed")
  if tags.aether_supplies then annotated[#annotated+1]={entity=e,ports=tags.aether_supplies}end
  counts[e.name]=(counts[e.name]or 0)+1
  assert(original or not e.name:find("infinity"),"cheat entity in prototype")
  local b=e.bounding_box;xmin=math.min(xmin,b.left_top.x);ymin=math.min(ymin,b.left_top.y);xmax=math.max(xmax,b.right_bottom.x);ymax=math.max(ymax,b.right_bottom.y)
  if e.type=="transport-belt"then belts=belts+1 end
  if e.type=="underground-belt"then underground=underground+1 end
  if e.type=="assembling-machine"or e.type=="furnace"then f.machines[#f.machines+1]=e end
  if raw[number]then f.feeds[#f.feeds+1]={entity=e,name=raw[number]}end
 end
 -- Original chest filters are the reference supply contract; all feeding is test-only.
 -- Fluid networks are fed only at external raw-fluid pipes, never directly into machines.
 for _,entry in ipairs(built.plan.pipe_sinks or {})do
  if c.args.result.missing["fluid/"..entry.fluid]then error("external fluid counted as internal sink")end
 end
  -- Match external plain pipes using their fluidbox filter (AutoPrint places isolated raw headers).
 local fluidnames={};for k in pairs(c.args.result.missing)do if k:sub(1,6)=="fluid/"then fluidnames[#fluidnames+1]=k:sub(7)end end
 f.fluidnames=fluidnames;f.fluidpipes={}
 f.raw=c.args.result.missing
 if not original then
  local vector={[defines.direction.east]={1,0},[defines.direction.west]={-1,0},[defines.direction.north]={0,-1},[defines.direction.south]={0,1}}
  local seen={};local ports={}
  for _,entry in ipairs(annotated)do
   local first=entry.ports[1];local v=assert(vector[first.direction]);local upstream
   for distance=1,2 do
    local pos={entry.entity.position.x-v[1]*distance,entry.entity.position.y-v[2]*distance}
    local name=first.type=="fluid"and"pipe"or"transport-belt"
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
    ports[#ports+1]={type=port.type,name=port.name,rate=port.rate,direction=port.direction,position=entry.entity.position}
   end
   if first.type=="fluid"then f.fluidpipes[#f.fluidpipes+1]={entity=upstream,name=first.name}
   else f.feeds[#f.feeds+1]={entity=upstream,names=names,name=names[1]}end
  end
  for name in pairs(c.args.result.missing)do assert(seen[name],"external resource has no connectable input: "..name)end
  f.ports=ports
 end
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
 for _,e in pairs(s.find_entities_filtered{type={"transport-belt","underground-belt"}})do
  local bn=e.belt_neighbours
  if not next(bn.outputs)then f.outputs[#f.outputs+1]=e end
 end
 local row={name=c.name,target=c.target,requested=c.rate,mode=c.mode,objects=#entities,machines=#f.machines,area=(xmax-xmin)*(ymax-ymin),width=xmax-xmin,height=ymax-ymin,belts=belts,underground_endpoints=underground,counts=counts,raw=c.args.result.missing,steps=c.args.result.steps,blueprint_export_import=true,supply_points=#f.feeds,fluid_supply_points=#f.fluidpipes,ports=f.ports,compact=built.compact,routes=built.routes,pipes=built.pipes}
  row.generation_profile=tostring(c.prof);row.prefs=c.args.prefs
 row.failed_placements=built.plan.failed;row.verification=c.previous and c.previous.verification or Verify.digest(Verify.check{surface=c.args.stamp_surface,plan_surface=c.args.plan_surface,force=force,built=built,result=c.args.result,targets=c.args.targets,real=true,u=Compact.LANE_U,ins_ips=built.ins_ips,long_ips=built.long_ips})
 if c.previous then
  for _,key in ipairs({"compact","routes","pipes","failed_placements"})do row[key]=c.previous[key]end
 end
 f.row=row;report.scenarios[#report.scenarios+1]=row;fixtures[#fixtures+1]=f;c.inv.destroy();game.delete_surface(c.args.stamp_surface);write()
end
script.on_event(defines.events.on_tick,function(ev)
 if done then return end
 local ok,err=xpcall(function()
 if not force then
  assert(script.active_mods.base=="2.1.24");force=game.create_force("next-test");force.research_all_technologies()
  local probe={plan_surface=game.surfaces.nauvis,force=force,targets={{kind="item",name="automation-science-pack",rate=45}},prefs={unit="min",external={["item/iron-plate"]=true}}}
  local external=P.solve(probe);assert(external.missing["item/iron-plate"]>0,"external selection ignored")
  for _,step in ipairs(external.steps)do assert(step.recipe~="iron-plate","external ingredient produced internally")end
  probe.prefs.external={};local internal=P.solve(probe);assert(not internal.missing["item/iron-plate"],"internal selection ignored")
  local locked=game.create_force("locked-test");probe.force=locked;probe.targets={{kind="item",name="production-science-pack",rate=45}}
  for _,step in ipairs(P.solve(probe).steps)do assert(locked.recipes[step.recipe].enabled,"locked recipe selected")end
  report.selection_checks=true
  for _,t in pairs(force.technologies)do for _,e in pairs(t.prototype.effects)do if e.type=="change-recipe-productivity"then t.researched=false;break end end end
 end
 if not original and not report.fluid_isolation then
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
 if index<=#specs*2 then
  if not current then
   local spec=specs[math.floor((index-1)/2)+1];local mode=index%2==1 and "classic"or "compact"
   local args={plan_surface=game.surfaces.nauvis,stamp_surface=surface(spec[1].."-"..mode.."-lab"),force=force,origin={x=0,y=0},keep=true,trace=true,mode=mode,targets={{kind="item",name=spec[2],rate=spec[3]}},prefs={unit="min",belt="transport-belt",inserter="fast-inserter",surplus="off",external={["item/iron-plate"]=true,["item/copper-plate"]=true,["item/steel-plate"]=true,["item/stone-brick"]=true,["item/plastic-bar"]=true,["fluid/water"]=true}}}
    if spec[1]=="rails"then args.prefs.external["item/iron-stick"]=true end
    if spec[1]=="battery-chain"then
     args.prefs.recipe_for={["fluid/sulfuric-acid"]="sulfuric-acid"}
    end
   local previous=replay and replay[spec[1].."-"..mode]
   local result=previous and {missing=previous.raw,steps=previous.steps}or P.solve(args);assert(result and not result.unconverged,"solver did not converge");args.result=result
   local inv=game.create_inventory(1);inv[1].set_stack("blueprint");args.blueprint=inv[1]
   if previous then assert(inv[1].import_stack(previous.blueprint)==0)end
   current={previous=previous,args=args,inv=inv,bp=inv[1],target=spec[2],rate=spec[3],name=spec[1].."-"..mode,mode=mode,prof=helpers.create_profiler(true)}
   if not previous and mode=="compact"then current.job=Compact.job_new(args);current.job.sliced=true end
   if not previous and mode=="classic" and staged_classic then
    current.build=P.build_begin(args,nil);args.fast=true;args.deact={}
   end
   log("NEXT_BEGIN "..current.name)
  end
  local c=current;local b
  local phase=c.job and (c.job.phase.."/"..(c.job.ev and c.job.ev.bs and c.job.ev.bs.stage or ""))
    or (c.build and c.build.stage or "classic")
  log("NEXT_SLICE_BEGIN "..c.name.." "..phase)
  local slice=helpers.create_profiler()
  if c.previous then b={plan={}}
  elseif c.job then b=Compact.job_step(c.job,c.args,P)
  elseif c.build then b=P.build_step(c.args,c.build,Jobs.CLASSIC_BUDGET)
  else b=P.build(c.args)end
  slice.stop();c.prof.add(slice);log({"", "NEXT_SLICE ",c.name," ",phase," ",slice})
    if b then
     for _,e in ipairs(c.args.deact or {}) do if e.valid then e.disabled_by_script=false end end
     if b.routes and b.routes.passive then assert(b.routes.total==b.routes.routed+#b.routes.unrouted,"inconsistent route count") end
     finish(c,b);log("NEXT_END "..c.name);current=nil;index=index+1
    end
 end
 for _,f in ipairs(fixtures)do if not f.finished then
  local elapsed=ev.tick-f.started
  -- Fluid storages become available on the tick after reviving recipe ghosts.
  if elapsed>0 and not f.fluids_connected then
   if original then connect_fluids(f)else f.fluids_connected=true end
  end
  for _,feed in ipairs(f.feeds)do
   local e=feed.entity
   if e.type=="container"then e.insert{name=feed.name,count=100}
   else for lane=1,2 do e.get_transport_line(lane).insert_at_back{name=feed.names and (feed.names[lane]or feed.names[1])or feed.name,count=1}end end
  end
  for _,feed in ipairs(f.fluidpipes)do feed.entity.insert_fluid{name=feed.name,amount=1000}end
  local count=0
  for _,e in ipairs(f.outputs)do for lane=1,e.get_max_transport_line_index()do count=count+e.get_transport_line(lane).remove_item{name=f.row.target,count=100}end end
  if elapsed>warmup then
   f.delivered=f.delivered+count
   local sample=math.ceil((elapsed-warmup)/(window/5))
   f.samples[sample]=(f.samples[sample] or 0)+count
  end
  local stats=force.get_item_production_statistics(f.surface)
   if elapsed==warmup then
    f.produced_before=stats.get_input_count(f.row.target);f.before={};f.step_before={}
    for _,step in ipairs(f.row.steps)do local item=step.item:match("^item/(.+)$");if item then f.step_before[item]=stats.get_input_count(item) end end
    for i,e in ipairs(f.machines)do f.before[i]=e.products_finished end
   end
  if elapsed==warmup+window then
    f.finished=true;local row=f.row;row.warmup_ticks=warmup;row.measurement_ticks=window;row.delivered_per_minute=f.delivered*3600/window;row.produced_per_minute=(stats.get_input_count(row.target)-f.produced_before)*3600/window
    row.delivered_per_minute_samples={}
    for i,n in ipairs(f.samples) do row.delivered_per_minute_samples[i]=n*18000/window end
    row.item_production={};for item,before in pairs(f.step_before)do row.item_production[item]=(stats.get_input_count(item)-before)*3600/window end
   row.consumers={};local active=true
    for i,e in ipairs(f.machines)do
     local n=e.products_finished-f.before[i];active=active and e.energy>0
     local recipe=e.get_recipe();local stock={};local inv=e.get_inventory(defines.inventory.crafter_input)
     if recipe and inv then for _,ing in ipairs(recipe.ingredients)do
      if ing.type=="item"then stock[ing.name]=inv.get_item_count(ing.name) end
     end end
     row.consumers[#row.consumers+1]={recipe=recipe and recipe.name,finished=n,powered=e.energy>0,status=e.status,stock=stock,position=e.position,productivity=e.productivity_bonus}
    end
   row.ok=active and row.delivered_per_minute>=row.requested;write()
  end
 end end
 if index>#specs*2 then local complete=true;for _,f in ipairs(fixtures)do complete=complete and f.finished end
  if complete then report.status="passed";for _,f in ipairs(fixtures)do if not f.row.ok then report.status="failed"end end;done=true;write()end
 end
 end,debug.traceback)
 if not ok then report.status="error";report.error=err;done=true;write();log(err)end
end)
