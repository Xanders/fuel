require "./session_spec"
require "http/server"

class PollPresenceRules < CounterRules
  property watched : String? = nil
  property forbidden = false

  def authorize(state : JSON::Any, actor : String, progress : JSON::Any) : Nil
    if actor == @watched
      raise Fuel::Error.new("forbidden") if @forbidden
    end
  end
end

class SettledPollPresenceRules < PollPresenceRules
  def result(state : JSON::Any, actor : String) : Fuel::GameResult?
    if state["value"].as_i >= 3
      Fuel::GameResult.new("counter", 3_i64, "Player", JSON.parse(%({"completed":true})))
    end
  end
end

describe Fuel::EventTokens do
  it "binds the issuer's audience, key and exact five-minute lifetime" do
    room = Fuel::Sessions.new(CounterRules.new).create("viewer", "solo", 1)
    tokens = Fuel::EventTokens.new("game", "t" * 32)
    now = Time.unix_ms(1780000000123_i64)
    issued = tokens.issue("viewer", "binding", room, room.event_stream("viewer", JSON.parse("{}")), now)
    header = "Bearer #{issued["access_token"].as_s}"
    tokens.verify(header, now + 299999.milliseconds).actor.should eq("viewer")
    expect_raises(Fuel::Error, "event_token_expired") { tokens.verify(header, now + 300.seconds) }
    expect_raises(Fuel::Error, "invalid_event_token") { Fuel::EventTokens.new("other", "t" * 32).verify(header, now) }
    expect_raises(Fuel::Error, "invalid_event_token") { Fuel::EventTokens.new("game", "u" * 32).verify(header, now) }
  end

  it "coalesces a revision between subscription and sleep and isolates re-admission" do
    sessions = Fuel::Sessions.new(CounterRules.new)
    room = sessions.create("viewer", "duel", late_join: true)
    sessions.join("peer", room.id)
    tokens = Fuel::EventTokens.new("game", "t" * 32)
    issued = tokens.issue("viewer", "binding", room, room.event_stream("viewer", JSON.parse("{}")))
    grant = tokens.verify("Bearer #{issued["access_token"].as_s}")
    signal = room.event_read(grant, "1", true).as(Channel(Nil))
    room.ready("peer")
    room.command("peer", room.epoch, "move", 1_i64, Fuel.json({amount: 1}))
    signal.closed?.should be_true
    room.event_read(grant, "1", false).as(JSON::Any)["revision"].should eq("3")
    room.leave("viewer")
    room.join(["viewer"])
    expect_raises(Fuel::Error, "session_lost") { room.event_read(grant, nil, true) }
  end
end

if url = ENV["FUEL_TEST_DATABASE_URL"]?
  describe "long-poll presence" do
    it "serves a private snapshot with storage closed and no fresh authorization" do
      store = Fuel::Store.new(url, "poll_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      credential = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
      actor = store.bootstrap(credential, "test")
      rules = SettledPollPresenceRules.new
      rooms = Fuel::Sessions.new(rules)
      room = rooms.create(actor, "solo", 1)
      server = HTTP::Server.new(Fuel::Handler.new(store, rooms, [] of String))
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      client = HTTP::Client.new(address.address, address.port)
      begin
        headers = HTTP::Headers{"Authorization" => "Fuel #{credential.id}:#{credential.secret}"}
        issued = client.post("/fuel/v1/auth/event-token", headers, {session_id: room.id}.to_json)
        issued.status_code.should eq(200)
        token = JSON.parse(issued.body)["data"]["access_token"].as_s
        soon = Fuel::EventTokens.new(store.namespace, store.digest("event-signing-key", "/fuel/v1"))
        short = soon.issue(actor, credential.id, room, room.event_stream(actor, JSON.parse("{}")), Time.utc - 299.seconds)
        store.close
        expiry = client.get("/fuel/v1/sessions/#{room.id}/events?cursor=0", HTTP::Headers{"Authorization" => "Bearer #{short["access_token"].as_s}"})
        expiry.status_code.should eq(401)
        JSON.parse(expiry.body)["error"].should eq("event_token_expired")
        room.command(actor, room.epoch, "finish", 0_i64, Fuel.json({amount: 3}))
        rules.watched = actor
        rules.forbidden = true
        response = client.get("/fuel/v1/sessions/#{room.id}/events", HTTP::Headers{"Authorization" => "Bearer #{token}"})
        response.status_code.should eq(200)
        JSON.parse(response.body)["data"]["session_id"].should eq(room.id)
        room.pending_result?.should be_true
      ensure
        client.close
        server.close
      end
    end
    [false, true].each do |settled|
      it "does not renew a disconnected request (settled result: #{settled})" do
        store = Fuel::Store.new(url, "poll_#{Fuel.id}", "d" * 32, "p" * 32)
        store.migrate
        credential = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
        actor = store.bootstrap(credential, "test")
        rules = settled ? SettledPollPresenceRules.new : PollPresenceRules.new
        rooms = Fuel::Sessions.new(rules)
        room = rooms.create(actor, "duel", 2)
        rooms.join("other", room.id)
        if settled
          room.command(actor, room.epoch, "finish", room.snapshot(actor)["revision"].as_s.to_i64, Fuel.json({amount: 3}))
          room.persist_result(store, credential)
        end
        snapshot = room.snapshot(actor)
        rules.watched = actor
        handler = Fuel::Handler.new(store, rooms, ["https://game.example"])
        server = HTTP::Server.new(handler)
        address = server.bind_tcp("127.0.0.1", 0)
        spawn { server.listen }
        socket = TCPSocket.new(address.address, address.port)
        begin
          bearer = event_headers(address, room, credential)
          socket << "GET /fuel/v1/sessions/#{room.id}/events?cursor=#{snapshot["revision"].as_s}&epoch=#{room.epoch} HTTP/1.1\r\nHost: game.example\r\nAuthorization: #{bearer["Authorization"]}\r\n\r\n"
          socket.flush
          wait_for_poll(handler)
          socket.close
          sleep 180.milliseconds
          room.ready("other") if settled
          room.snapshot("other")
          room.expire_idle(150.milliseconds)
          room.member?(actor).should be_false
          room.member?("other").should be_true
        ensure
          handler.close
          socket.close unless socket.closed?
          room.leave(actor, force: true)
          server.close
        end
      end
    end

    it "wakes on a private revision, trusts the issued token until expiry and refuses renewal" do
      store = Fuel::Store.new(url, "poll_#{Fuel.id}", "d" * 32, "p" * 32)
      store.migrate
      credential = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
      actor = store.bootstrap(credential, "test")
      rules = PollPresenceRules.new
      rooms = Fuel::Sessions.new(rules)
      room = rooms.create(actor, "duel", 2)
      rooms.join("peer", room.id)
      headers = HTTP::Headers{"Authorization" => "Fuel #{credential.id}:#{credential.secret}"}
      handler = Fuel::Handler.new(store, rooms, [] of String)
      server = HTTP::Server.new(handler)
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      client = HTTP::Client.new(address.address, address.port)
      begin
        issue = -> { client.post("/fuel/v1/auth/event-token", headers, {session_id: room.id}.to_json) }
        grant = JSON.parse(issue.call.body)["data"]
        grant["expires_in"].should eq(300)
        bearer = HTTP::Headers{"Authorization" => "Bearer #{grant["access_token"].as_s}"}
        path = "/fuel/v1/sessions/#{room.id}/events"
        client.get(path, headers.dup).status_code.should eq(401)
        client.get("#{path}?epoch=old", bearer.dup).status_code.should eq(409)
        response = Channel(HTTP::Client::Response).new(1)
        spawn { response.send(HTTP::Client.get("http://127.0.0.1:#{address.port}#{path}?cursor=1", bearer.dup)) }
        wait_for_poll(handler)
        client.get(path, bearer.dup).status_code.should eq(429)
        rules.watched = actor
        rules.forbidden = true
        issue.call.status_code.should eq(403)
        store.revoke(credential, credential.id, confirmed_last: true)
        issue.call.status_code.should eq(401)
        store.close
        room.ready("peer")
        select
        when result = response.receive
          result.status_code.should eq(200)
          JSON.parse(result.body)["data"]["revision"].should eq("2")
        when timeout(2.seconds)
          fail "change did not wake the waiter"
        end
        client.get(path, bearer.dup).status_code.should eq(200)
        client.get("/fuel/v1/sessions/another/events", bearer.dup).status_code.should eq(401)
      ensure
        client.close
        handler.close
        server.close
      end
    end
  end
end
