require "./spec_helper"

class GuildRules < Fuel::AccountRules
  def initial(account : String, now : Int64) : JSON::Any
    Fuel.json({coins: 3})
  end

  def public_action?(name : String) : Bool
    name.in?("create", "join", "leave", "build", "use", "inspect", "fail", "eligible")
  end

  def apply(tx : Fuel::AccountTransaction, actor : String, action : String, payload : JSON::Any, now : Int64) : JSON::Any
    group = tx.guild
    wallet = tx.get(actor)
    case action
    when "create"
      group.create(Fuel.json({marks: 0}))
    when "join"
      group.join(payload["id"].as_s)
    when "eligible"
      return Fuel.json({eligible: group.member?(payload["actor"].as_s)})
    when "leave"
      group.leave
      return Fuel.json({left: true})
    when "build", "fail"
      Fuel.check(wallet["coins"].as_i > 0, "insufficient")
      wallet.as_h["coins"] = JSON::Any.new(wallet["coins"].as_i - 1)
      tx.save(actor, wallet)
      group.save(Fuel.json({marks: group.state["marks"].as_i + 1}))
      raise Fuel::Error.new("cancelled") if action == "fail"
    when "use"
      Fuel.check(group.state["marks"].as_i > 0, "empty")
      group.save(Fuel.json({marks: group.state["marks"].as_i - 1}))
      wallet.as_h["coins"] = JSON::Any.new(wallet["coins"].as_i + 1)
      tx.save(actor, wallet)
    end
    Fuel.json({guild_id: group.id, members: group.size, marks: group.state["marks"], coins: wallet["coins"]})
  end
end

if url = ENV["FUEL_TEST_DATABASE_URL"]?
  describe "persistent guilds" do
    ns = "guilds_#{Fuel.id}"
    store = Fuel::Store.new(url, ns, "d" * 32, "p" * 32)
    store.migrate
    rules = GuildRules.new
    empty = JSON.parse("{}")
    guest = -> {
      credential = Fuel::Credential.new(Fuel.id, Random::Secure.hex(32))
      store.bootstrap(credential, Fuel.id)
      credential
    }

    it "does not let stored rule context use a released connection" do
      saved = nil.as(Fuel::GuildTransaction?)
      store.db.transaction do |tx|
        Fuel::GuildTransaction.open(tx.connection, ns, Fuel.id) { |g| saved = g }
      end
      expect_raises(Fuel::Error, "transaction_closed") { saved.not_nil!.id? }
    end

    it "commits personal and shared changes once across restarts, failures and competing consumers" do
      a, b, c = guest.call, guest.call, guest.call
      invite = store.execute(a, Fuel.id, "create", empty, rules)["reply"]["guild_id"]
      request = Fuel.json({id: invite})
      [b, c].each { |p| store.execute(p, Fuel.id, "join", request, rules) }
      expect_raises(Fuel::Error, "cancelled") { store.execute(a, "rejected", "fail", empty, rules) }
      expect_raises(Fuel::Error, "not_found") { store.operation(a, "rejected") }
      receipt = store.execute(a, "invest", "build", empty, rules)
      receipt["reply"]["coins"].should eq(2)
      receipt["reply"]["marks"].should eq(1)
      store.execute(a, "invest", "build", empty, rules).should eq(receipt)
      expect_raises(Fuel::Error, "conflict") { store.execute(a, "invest", "build", request, rules) }
      reopened = Fuel::Store.new(url, ns, "d" * 32, "p" * 32)
      begin
        reopened.migrate
        done = Channel(Tuple(Fuel::Credential, String)).new(2)
        [b, c].each do |p|
          spawn do
            begin
              reopened.execute(p, "take", "use", empty, rules)
              done.send({p, "applied"})
            rescue error
              done.send({p, error.message.to_s})
            end
          end
        end
        outcomes = [done.receive, done.receive]
        outcomes.map(&.[1]).sort.should eq(["applied", "empty"])
        winner = outcomes.find { |_, result| result == "applied" }.not_nil![0]
        reopened.execute(winner, "take", "use", empty, rules).should eq(reopened.operation(winner, "take"))
        reopened.account(winner, rules)["progress"]["coins"].should eq(4)
        reopened.execute(a, Fuel.id, "inspect", empty, rules)["reply"]["marks"].should eq(0)
      ensure
        reopened.close
      end
    end

    it "checks only current members of the acting guild across leave and account removal" do
      a, b = guest.call, guest.call
      account = store.bootstrap(a, Fuel.id)
      who = Fuel.json({actor: account})
      invite = store.execute(a, Fuel.id, "create", empty, rules)["reply"]["guild_id"]
      payload = Fuel.json({id: invite})
      store.execute(b, Fuel.id, "join", payload, rules)
      store.execute(b, Fuel.id, "eligible", who, rules)["reply"]["eligible"].should be_true
      store.execute(a, Fuel.id, "leave", empty, rules)
      store.execute(b, Fuel.id, "eligible", who, rules)["reply"]["eligible"].should be_false
      store.execute(a, Fuel.id, "join", payload, rules)
      store.delete_account(a, true, Random::Secure.hex(32), account)
      store.execute(b, Fuel.id, "eligible", who, rules)["reply"]["eligible"].should be_false
      store.execute(b, Fuel.id, "inspect", empty, rules)["reply"]["members"].should eq(1)
      store.execute(b, Fuel.id, "leave", empty, rules)
      expect_raises(Fuel::Error, "guild_missing") { store.execute(guest.call, Fuel.id, "join", payload, rules) }
    end

    it "serializes the last seat and dissolves an empty group on account deletion" do
      members = Array.new(7) { guest.call }
      first = store.bootstrap(members.first, Fuel.id)
      invite = store.execute(members.first, Fuel.id, "create", empty, rules)["reply"]["guild_id"]
      payload = Fuel.json({id: invite})
      members[1, 4].each { |p| store.execute(p, Fuel.id, "join", payload, rules) }
      outcomes = Channel(String).new(2)
      members.last(2).each do |p|
        spawn do
          begin
            store.execute(p, Fuel.id, "join", payload, rules)
            outcomes.send("joined")
          rescue error
            outcomes.send(error.message.to_s)
          end
        end
      end
      [outcomes.receive, outcomes.receive].sort.should eq(["guild_full", "joined"])
      store.execute(members.first, Fuel.id, "inspect", empty, rules)["reply"]["members"].should eq(6)
      expect_raises(Fuel::Error, "already_in_guild") { store.execute(members.first, Fuel.id, "create", empty, rules) }
      members[1..].each do |p|
        begin
          store.execute(p, Fuel.id, "leave", empty, rules)
        rescue error : Fuel::Error
          error.code.should eq("not_in_guild")
        end
        expect_raises(Fuel::Error, "not_in_guild") { store.execute(p, Fuel.id, "build", empty, rules) }
      end
      store.delete_account(members.first, true, Random::Secure.hex(32), first)
      expect_raises(Fuel::Error, "guild_missing") { store.execute(members.last, Fuel.id, "join", payload, rules) }
    end
  end
end
