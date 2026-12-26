require "./presence_spec"
require "./effects_spec"

class Fuel::Room
  def turnover_counts_for_spec
    @mutex.synchronize { {@view_revisions.size, @receipt_sequences.size, @receipts.size} }
  end
end

class FieldRules < CounterRules
  getter ticks = 0
  getter projections = 0

  def tick?(state : JSON::Any, presence : Fuel::SessionPresence) : Bool
    presence.connected.any? { |actor| actor != "spectator" }
  end

  def tick(state : JSON::Any, dt : Time::Span) : JSON::Any
    @ticks += 1
    state
  end

  def project(state : JSON::Any, actor : String) : JSON::Any
    @projections += 1
    state
  end
end

class PersonalFieldRules < CounterRules
  def initial : JSON::Any
    Fuel.json({field: {value: 0}})
  end

  def project(state : JSON::Any, actor : String) : JSON::Any
    raise "projection leaked" if state["field"]["me"]?
    state["field"].as_h["me"] = JSON::Any.new(actor)
    state["field"]
  end

  def result(state : JSON::Any, actor : String) : Fuel::GameResult?
    raise "result leaked" if state["field"]["me"]?
    state["field"].as_h["me"] = JSON::Any.new(actor)
    nil
  end
end

class DepartingFieldRules < LobbyRules
  def leave(state : JSON::Any, actor : String) : JSON::Any
    state["members"].as_a.reject! { |member| member == actor }
    state
  end

  def project(state : JSON::Any, actor : String) : JSON::Any
    raise "invalid viewer" if actor == "bob" && !state["members"].as_a.includes?("alice")
    state
  end
end

class MovementRules < Fuel::RealtimeRules
  getter batches = [] of Hash(String, JSON::Any)
  property paused = false

  def tick?(state : JSON::Any, presence : Fuel::SessionPresence) : Bool
    !@paused
  end

  def initial : JSON::Any
    Fuel.json({value: 0})
  end

  def project(state : JSON::Any, actor : String) : JSON::Any
    state
  end

  def apply(state : JSON::Any, actor : String, action : JSON::Any) : JSON::Any
    Fuel.json({value: state["value"].as_i + 1})
  end

  def latest_input?(actor : String, action : JSON::Any) : Bool
    action["type"] == "move"
  end

  def tick_with_inputs(state : JSON::Any, dt : Time::Span, presence : Fuel::SessionPresence, latest : Hash(String, JSON::Any), events : Fuel::SessionEvents) : JSON::Any
    @batches << latest
    state
  end
end

class SavingMovementRules < MovementRules
  def effects(state : JSON::Any, now : Int64) : Array(Fuel::Effect)
    return [] of Fuel::Effect if state["value"] == 0
    [Fuel::Effect.new("point", "alice", "grant", JSON.parse("{}"), now)]
  end
end

class FinalMovementRules < MovementRules
  def finished?(state : JSON::Any) : Bool
    state["value"] == 1
  end
end

class FailingResultRules < CounterRules
  def result(state : JSON::Any, actor : String) : Fuel::GameResult?
    raise Fuel::Error.new("session_ended") if state["value"].as_i == 1
    nil
  end
end

describe "shared late-join fields" do
  it "encodes the current private socket projection with the same data as a snapshot" do
    room = Fuel::Room.new(PersonalFieldRules.new, "alice", "field", 2, false)
    room.join(["bob"])
    first = room.connect("alice")
    current = room.connect("alice")
    expect_raises(Fuel::Error, "stale_connection") { room.socket_frame("alice", first, JSON.parse("{}")) }
    frame = JSON.parse(room.socket_frame("alice", current, JSON.parse("{}")))
    frame["account_id"].should eq("alice")
    frame["generation"].should eq(current)
    frame["wire_version"].should eq(1)
    frame["data"]["state"]["me"].should eq("alice")
    expected = room.snapshot("alice", current)
    expected.as_h.delete("server_time")
    frame["data"].as_h.delete("server_time")
    frame["data"].should eq(expected)
    frame["data"]["state"].as_h.clear
    room.snapshot("bob")["state"]["me"].should eq("bob")
  end

  it "records a published discrete input before evaluating game results" do
    room = Fuel::Room.new(FailingResultRules.new, "alice", "field", 2, false, late_join: false)
    generation = room.connect("alice")
    action = Fuel.json({amount: 1})
    expect_raises(Fuel::Error, "session_ended") { room.socket_input("alice", generation, 7_i64, action) }
    room.snapshot("alice")["last_input"].should eq("7")
    expect_raises(Fuel::Error, "stale_input") { room.socket_input("alice", generation, 7_i64, action) }
    expect_raises(Fuel::Error, "not_joinable") { room.join(["bob"]) }
    room.snapshot("alice")["state"]["value"].as_i.should eq(1)
  end

  it "publishes a private input reset on disconnect and socket replacement while paused" do
    rules = MovementRules.new
    rules.paused = true
    room = Fuel::Room.new(rules, "alice", "field", 2, false)
    room.join(["bob"])
    first = room.connect("alice")
    spectator = room.snapshot("bob")["revision"]
    room.socket_input("alice", first, 7_i64, Fuel.json({type: "move"}))
    accepted = room.snapshot("alice")["revision"]
    room.disconnect("alice", first)
    offline = room.snapshot("alice")
    offline["last_input"].should eq("-1")
    offline["revision"].should_not eq(accepted)
    second = room.connect("alice")
    room.socket_input("alice", second, 1_i64, Fuel.json({type: "move"}))
    previous = room.snapshot("alice")["revision"]
    current = room.connect("alice")
    replaced = room.snapshot("alice", current)
    replaced["last_input"].should eq("-1")
    replaced["revision"].should_not eq(previous)
    room.socket_input("alice", current, 0_i64, Fuel.json({type: "move"}))
    room.disconnect("alice", second)
    room.snapshot("alice", current)["last_input"].should eq("0")
    room.snapshot("bob")["revision"].should eq(spectator)
  end

  it "never serves an old projection when another viewer fails after forced departure" do
    room = Fuel::Room.new(DepartingFieldRules.new, "alice", "field", 3, false)
    room.join(["bob", "carol"])
    before = room.snapshot("carol")
    before["state"]["members"].as_a.should contain("alice")
    room.leave("alice", force: true)
    expect_raises(Exception, "invalid viewer") { room.snapshot("bob") }
    room.member?("alice").should be_false
    room.leave("alice", force: true)
    current = room.snapshot("carol")
    current["state"]["members"].as_a.should_not contain("alice")
    current["revision"].should_not eq(before["revision"])
  end

  it "acknowledges queued controls on the sender snapshot even while paused" do
    rules = MovementRules.new
    room = Fuel::Room.new(rules, "alice", "field", 2, false)
    room.join(["bob"])
    generation = room.connect("alice")
    rules.paused = true
    before = room.snapshot("alice")["revision"]
    other = room.snapshot("bob")["revision"]
    room.socket_input("alice", generation, 0_i64, Fuel.json({type: "move"}))
    room.tick(50.milliseconds)
    after = room.snapshot("alice", generation)
    after["revision"].should_not eq(before)
    after["last_input"].should eq("0")
    room.snapshot("bob")["revision"].should eq(other)
  end

  it "rejects movement while saving is quarantined without advancing the sequence" do
    rules = SavingMovementRules.new
    room = Fuel::Room.new(rules, "alice", "field", 1, false)
    generation = room.connect("alice")
    room.input("alice", generation, 0_i64, Fuel.json({type: "pick"}))
    room.retry_effect(room.begin_effect.not_nil!, "conflict")
    expect_raises(Fuel::Error, "saving_backlog") do
      room.input("alice", generation, 1_i64, Fuel.json({type: "move"}))
    end
    room.snapshot("alice")["last_input"].should eq("0")
    room.tick(50.milliseconds)
    rules.batches.all?(&.empty?).should be_true
  end

  it "discards movement when a discrete action finishes the simulation without results" do
    rules = FinalMovementRules.new
    room = Fuel::Room.new(rules, "alice", "field", 1, false)
    generation = room.connect("alice")
    room.input("alice", generation, 0_i64, Fuel.json({type: "move"}))
    room.input("alice", generation, 1_i64, Fuel.json({type: "finish"}))
    room.tick(50.milliseconds)
    rules.batches.first.should be_empty
  end

  it "keeps only the latest accepted control across a pause and consumes it once" do
    rules = MovementRules.new
    room = Fuel::Room.new(rules, "alice", "field", 1, false)
    generation = room.connect("alice")
    rules.paused = true
    accepted = room.input("alice", generation, 0_i64, Fuel.json({type: "move", x: 1}))
    accepted["last_input"].should eq("0")
    room.tick(50.milliseconds)
    rules.batches.should be_empty
    room.input("alice", generation, 1_i64, Fuel.json({type: "move", x: 2}))
    rules.paused = false
    2.times { room.tick(50.milliseconds) }
    rules.batches.first["alice"]["x"].as_i.should eq(2)
    rules.batches.last.should be_empty
  end

  it "coalesces movement per generation, keeps discrete actions and forgets departed input" do
    rules = MovementRules.new
    room = Fuel::Room.new(rules, "alice", "field", 2, false)
    room.join(["bob"])
    first = room.connect("alice")
    other = room.connect("bob")
    room.input("alice", first, 0_i64, Fuel.json({type: "move", x: 1}))
    last = Fuel.json({type: "move", x: 2})
    room.input("alice", first, 1_i64, last)
    last.as_h.clear
    room.input("bob", other, 0_i64, Fuel.json({type: "move", x: 3}))
    room.input("alice", first, 2_i64, Fuel.json({type: "pick"}))
    room.input("alice", first, 3_i64, Fuel.json({type: "replay"}))
    expect_raises(Fuel::Error, "stale_input") { room.input("alice", first, 3_i64, Fuel.json({type: "move"})) }
    room.snapshot("alice")["state"]["value"].as_i.should eq(2)
    room.tick(50.milliseconds)
    rules.batches.first["alice"]["x"].as_i.should eq(2)
    rules.batches.first["bob"]["x"].as_i.should eq(3)
    room.input("alice", first, 4_i64, Fuel.json({type: "move"}))
    current = room.connect("alice")
    room.input("bob", other, 1_i64, Fuel.json({type: "move"}))
    room.disconnect("bob", other)
    room.tick(50.milliseconds)
    rules.batches.last.should be_empty
    room.input("alice", current, 0_i64, Fuel.json({type: "move"}))
    room.leave("alice")
    room.join(["alice"])
    room.tick(50.milliseconds)
    rules.batches.last.should be_empty
  end

  it "isolates nested private fields between viewers, results and the next step" do
    room = Fuel::Room.new(PersonalFieldRules.new, "alice", "field", 2, false, start_immediately: true)
    room.join(["bob"])
    2.times do
      room.tick(50.milliseconds)
      room.snapshot("bob")["state"]["me"].as_s.should eq("bob")
      room.snapshot("alice")["state"]["me"].as_s.should eq("alice")
    end
  end

  it "projects each member once per committed step and isolates returned snapshots" do
    rules = FieldRules.new
    room = Fuel::Room.new(rules, "alice", "field", 2, false, start_immediately: true)
    room.join(["bob"])
    room.connect("alice")
    before = rules.projections
    room.tick(50.milliseconds)
    rules.projections.should eq(before + 2)
    room.snapshot("alice")["state"].as_h.clear
    room.snapshot("alice")["state"]["value"].as_i.should eq(0)
  end

  it "admits exactly 50 players to one field and reuses a released seat" do
    modes = {"field" => Fuel::ModePolicy.new(50, shared: true, start_immediately: true)}
    sessions = Fuel::Sessions.new(CounterRules.new, modes: modes)
    room = sessions.create("owner", "field")
    49.times { |i| sessions.create("p#{i}", "field").id.should eq(room.id) }
    expect_raises(Fuel::Error, "full") { sessions.create("extra", "field") }
    room.leave("owner")
    sessions.create("extra", "field").members.size.should eq(50)
    expect_raises(Fuel::Error, "invalid_capacity") do
      Fuel::Sessions.new(CounterRules.new, modes: {"field" => Fuel::ModePolicy.new(51, shared: true)})
    end
    expect_raises(Fuel::Error, "invalid_capacity") { Fuel::Sessions.new(CounterRules.new).create("a", "x", 33) }
  end

  it "fences old commands and connections across repeated seat turnover" do
    sessions = Fuel::Sessions.new(CounterRules.new, modes: {"field" => Fuel::ModePolicy.new(2, shared: true)})
    room = sessions.create("anchor", "field")
    room.join(["visitor"])
    old = room.connect("visitor")
    revision = room.snapshot("visitor")["revision"].as_s.to_i64
    action = Fuel.json({amount: 1})
    room.command("visitor", room.epoch, "move", revision, action)
    room.leave("visitor")
    1050.times do |i|
      actor = "visitor#{i}"
      sessions.create(actor, "field").id.should eq(room.id)
      room.leave(actor)
    end
    room.turnover_counts_for_spec.should eq({1, 0, 0})
    room.join(["visitor"])
    current = room.connect("visitor")
    room.disconnect("visitor", old)
    expect_raises(Fuel::Error, "stale_connection") { room.input("visitor", old, 1_i64, action) }
    expect_raises(Fuel::Error, "revision_conflict") { room.command("visitor", room.epoch, "move", revision, action) }
    view = room.snapshot("visitor", current)
    view["revision"].as_s.to_i64.should be > revision
    view["state"]["value"].as_i.should eq(1)
  end

  it "advances past departed receipt cursors without carrying private payloads" do
    actor = Fuel.id
    sessions = Fuel::Sessions.new(EffectRules.new, modes: {"field" => Fuel::ModePolicy.new(2, shared: true)})
    room = sessions.create("anchor", "field")
    room.join([actor])
    2.times do |i|
      before = room.snapshot(actor)
      before["receipts"].as_a.should be_empty
      before["receipt_cursor"].as_s.to_i64.should be >= i
      room.command(actor, room.epoch, "cmd#{i}", before["revision"].as_s.to_i64, Fuel.json({id: "grant#{i}"}))
      expect_raises(Fuel::Error, "pending_result") { room.leave(actor) }
      room.finish_effect(room.begin_effect.not_nil!, {actor => Fuel.json({status: "applied"})})
      after = room.snapshot(actor)
      after["receipt_cursor"].as_s.to_i64.should be > before["receipt_cursor"].as_s.to_i64
      after["receipt_base"].should eq(after["receipt_cursor"])
      room.leave(actor)
      room.turnover_counts_for_spec.should eq({1, 0, 0})
      room.join([actor])
    end
  end

  it "keeps the default offline tick for existing games" do
    rules = PresenceRules.new
    room = Fuel::Room.new(rules, "alice", "duel", 2, false, start_immediately: true)
    room.tick(50.milliseconds)
    rules.observations.size.should eq(1)
    rules.observations.first.connected.should be_empty
  end

  it "pauses only the field without a live player and resumes on connection" do
    rules = FieldRules.new
    policy = Fuel::ModePolicy.new(50, shared: true, start_immediately: true)
    sessions = Fuel::Sessions.new(rules, modes: {"east" => policy, "west" => policy}, ttl: nil)
    east = sessions.create("spectator", "east")
    west = sessions.create("alice", "west")
    before = rules.projections
    sessions.tick(50.milliseconds)
    rules.projections.should eq(before)
    east.connect("spectator")
    west.connect("alice")
    sessions.tick(50.milliseconds)
    rules.ticks.should eq(1)
    sessions.create("bob", "east").id.should eq(east.id)
    connection = east.connect("bob")
    sessions.tick(50.milliseconds)
    rules.ticks.should eq(3)
    east.disconnect("bob", connection)
    sessions.tick(50.milliseconds)
    rules.ticks.should eq(4)
    east.connect("bob")
    sessions.tick(50.milliseconds)
    rules.ticks.should eq(6)
  end
end
