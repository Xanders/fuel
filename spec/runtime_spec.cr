require "./session_spec"
require "./account_spec"

class ResultRules < CounterRules
  def result(state : JSON::Any, actor : String) : Fuel::GameResult?
    if state["value"].as_i >= 3
      Fuel::GameResult.new("counter", 3_i64, "Player", JSON.parse(%({"completed":true})))
    end
  end
end

class WalletResultRules < ResultRules
  def result(state : JSON::Any, actor : String) : Fuel::GameResult?
    if state["value"].as_i >= 3
      Fuel::GameResult.new("counter", 3_i64, "Player", Fuel.json({coins: 200}))
    end
  end
end

class InvalidResultRules < ResultRules
  def initialize(@invalid : String, @progress : JSON::Any)
  end

  def result(state : JSON::Any, actor : String) : Fuel::GameResult?
    return super unless actor == @invalid
    Fuel::GameResult.new("counter", 3_i64, "Player", @progress)
  end
end

describe Fuel::Ticker do
  it "caps fixed-step catch-up after a long stall" do
    sessions = Fuel::Sessions.new(CounterRules.new)
    ticker = Fuel::Ticker.new(sessions, step: 50.milliseconds, max_steps: 3)
    ticker.advance(2.seconds).should eq(3)
    ticker.advance(0.seconds).should eq(0)
    ticker.advance(50.milliseconds).should eq(1)
  end
end

if url = ENV["FUEL_TEST_DATABASE_URL"]?
  describe "runtime settlement and revocation" do
    it "persists authoritative results on retry without applying the command twice" do
      store = Fuel::Store.new(url, "result_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      credential = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
      actor = store.bootstrap(credential, "test")
      room = Fuel::Room.new(ResultRules.new, actor, "solo", 1, false)
      action = JSON.parse(%({"amount":3}))
      room.command(actor, room.epoch, "finish", 0_i64, action)
      room.pending_result?.should be_true
      room.persist_result(store, credential)
      room.command(actor, room.epoch, "finish", 0_i64, action)
      room.persist_result(store, credential)
      room.pending_result?.should be_false
      store.leaderboard("counter").size.should eq(1)
      store.progress(credential)["completed"].as_bool.should be_true
    end

    it "keeps a second viewer's post-final action behind settlement but replays an existing receipt" do
      store = Fuel::Store.new(url, "order_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      rules = WalletRules.new
      sessions = Fuel::Sessions.new(WalletResultRules.new)
      handler = Fuel::Handler.new(store, sessions, [] of String, account_rules: rules)
      runtime = Fuel::Runtime.new(store, sessions, handler, rules)
      server = HTTP::Server.new(handler)
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      client = HTTP::Client.new(address.address, address.port)
      begin
        proofs = Array.new(3) { Fuel::Credential.new(Fuel.id, Random::Secure.hex(32)) }
        a, b, c = proofs.map { |proof| store.bootstrap(proof, Fuel.id) }
        room = sessions.create(a, "duel")
        sessions.join(b, room.id)
        bearer = event_headers(address, room, proofs[1])
        transfer = ->(i : Int32, target : String, id : String) {
          headers = HTTP::Headers{"Authorization" => "Fuel #{proofs[i].id}:#{proofs[i].secret}"}
          client.post("/fuel/v1/actions", headers, {id: id, action: "transfer", payload: {recipient: target, amount: 1}}.to_json)
        }
        prior = transfer.call(1, c, "prior")
        prior.status_code.should eq(200)
        room.command(a, room.epoch, "finish", 1_i64, Fuel.json({amount: 3}))
        final = client.get("/fuel/v1/sessions/#{room.id}/events", bearer)
        JSON.parse(final.body)["data"]["state"]["value"].should eq(3)
        JSON.parse(transfer.call(1, c, "prior").body).should eq(JSON.parse(prior.body))
        transfer.call(1, c, "after").status_code.should eq(503)
        transfer.call(2, b, "gift").status_code.should eq(503)
        runtime.pump_effects.should eq(1)
        deadline = Time.instant + 3.seconds
        while room.pending_result? && Time.instant < deadline
          sleep 5.milliseconds
        end
        saved = transfer.call(1, c, "after")
        saved.status_code.should eq(200)
        JSON.parse(transfer.call(1, c, "after").body).should eq(JSON.parse(saved.body))
        store.progress(proofs[1])["coins"].should eq(199)
      ensure
        client.close
        server.close
      end
    end

    it "continues unattended results without waiting for the next discovery pass" do
      store = Fuel::Store.new(url, "unattended_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      sessions = Fuel::Sessions.new(ResultRules.new)
      runtime = Fuel::Runtime.new(store, sessions, Fuel::Handler.new(store, sessions, [] of String), WalletRules.new, worker_limit: 1)
      rooms = Array.new(20) do
        actor = store.bootstrap(Fuel::Credential.new(Fuel.id, Random::Secure.hex(32)), Fuel.id)
        room = sessions.create(actor, "solo", 1)
        room.command(actor, room.epoch, "finish", 0_i64, Fuel.json({amount: 3}))
        room
      end
      runtime.server.bind_tcp("127.0.0.1", 0)
      completed = Channel(Exception?).new(1)
      spawn do
        runtime.listen
        completed.send(nil)
      rescue error
        completed.send(error)
      end
      begin
        deadline = Time.instant + 3.seconds
        while rooms.any?(&.pending_result?) && Time.instant < deadline
          sleep 5.milliseconds
        end
        rooms.count(&.pending_result?).should eq(0)
      ensure
        runtime.stop
        if error = completed.receive
          raise error
        end
      end
    end

    it "validates result text and nested keys while preserving literal escape sequences" do
      store = Fuel::Store.new(url, "text_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      proof = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
      actor = store.bootstrap(proof, Fuel.id)
      [JSON::Any.new("x" * 65537), Fuel.json([{"bad\0key" => true}])].each do |progress|
        expect_raises(Fuel::Error, "invalid_result") do
          store.settle_result(actor, "test", Fuel::GameResult.new("counter", 3_i64, "Player", progress))
        end
      end
      literal = Fuel.json({label: "\\u0000"})
      expect_raises(Fuel::Error, "invalid_result") do
        store.settle_result(actor, "test", Fuel::GameResult.new("counter", 3_i64, "bad\0name", literal))
      end
      store.settle_result(actor, "test", Fuel::GameResult.new("counter", 3_i64, "Player", literal)).should be_true
      store.progress(proof).should eq(literal)
    end

    {"NUL" => Fuel.json({nested: [{"label" => "bad\0value"}]}), "NaN" => JSON::Any.new(Float64::NAN)}.each do |kind, progress|
      it "quarantines #{kind} without retrying or blocking the other viewer" do
        store = Fuel::Store.new(url, "quarantine_#{Fuel.id}", "d" * 32, "p" * 32)
        store.migrate
        credentials = Array.new(2) { Fuel::Credential.new(Fuel.id, Random::Secure.hex(32)) }
        bad, good = credentials.map { |proof| store.bootstrap(proof, Fuel.id) }
        sessions = Fuel::Sessions.new(InvalidResultRules.new(bad, progress))
        runtime = Fuel::Runtime.new(store, sessions, Fuel::Handler.new(store, sessions, [] of String), WalletRules.new)
        room = sessions.create(bad, "duel")
        sessions.join(good, room.id)
        room.command(bad, room.epoch, "finish", 1_i64, Fuel.json({amount: 3}))
        runtime.pump_effects.should eq(1)
        deadline = Time.instant + 3.seconds
        while runtime.health["inflight"].as_i > 0 && Time.instant < deadline
          sleep 5.milliseconds
        end
        store.progress(credentials.last)["completed"].should eq(true)
        room.pending_work.should eq(1)
        sleep 1100.milliseconds
        runtime.pump_effects.should eq(0)
        runtime.health["quarantined_rooms"].should eq(1)
        room.snapshot(bad)["effect_error"].should eq("invalid_result")
        room.snapshot(good)["effect_error"].raw.should be_nil
      end
    end

    it "settles both players after the last move without any reader" do
      store = Fuel::Store.new(url, "settle_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      sessions = Fuel::Sessions.new(ResultRules.new)
      runtime = Fuel::Runtime.new(store, sessions, Fuel::Handler.new(store, sessions, [] of String), WalletRules.new)
      players = Array.new(2) { store.bootstrap(Fuel::Credential.new(Fuel.id, Random::Secure.hex(32)), "test") }
      room = sessions.create(players.first, "duel")
      sessions.join(players.last, room.id)
      room.command(players.first, room.epoch, "finish", room.snapshot(players.first)["revision"].as_s.to_i64, Fuel.json({amount: 3}))
      runtime.pump_effects.should eq(1)
      deadline = Time.instant + 3.seconds
      while room.pending_result? && Time.instant < deadline
        runtime.pump_effects
        sleep 5.milliseconds
      end
      room.pending_result?.should be_false
      store.leaderboard("counter").size.should eq(2)
      runtime.pump_effects.should eq(0)
    end

    it "revalidates a binding on an already open socket" do
      store = Fuel::Store.new(url, "revoke_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      credential = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
      actor = store.bootstrap(credential, "test")
      sessions = Fuel::Sessions.new(CounterRules.new)
      room = sessions.create(actor, "solo", 1)
      server = HTTP::Server.new(Fuel::Handler.new(store, sessions, [] of String))
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      headers = HTTP::Headers{"Authorization" => "Fuel #{credential.id}:#{credential.secret}"}
      socket = HTTP::WebSocket.new(address.address, "/fuel/v1/stream?session_id=#{room.id}", port: address.port, headers: headers)
      begin
        socket.receive.should be_a(String)
        store.revoke(credential, credential.id, confirmed_last: true)
        # At most one already-sent snapshot remains buffered before closure.
        5.times { break if socket.receive?.nil? }
        socket.closed?.should be_true
      ensure
        socket.close
        server.close
      end
    end
  end
end
