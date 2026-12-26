module Fuel
  # The owner account is already locked. Take at most one guild lock after
  # the account locks and count members in a fresh statement after waiting.
  class GuildTransaction
    # A borrowed connection and its membership guard have one lifetime.
    def dup
      self
    end

    def inspect(io : IO) : Nil
      io << "Fuel::GuildTransaction([redacted])"
    end

    def self.open(connection : DB::Connection, namespace : String, actor : String, &)
      guild = new(connection, namespace, actor)
      begin
        yield guild
      ensure
        guild.close
      end
    end

    private def initialize(@connection : DB::Connection?, @namespace : String, @actor : String)
    end

    protected def close
      @connection = nil
    end

    private def connection
      @connection || raise Error.new("transaction_closed")
    end

    @changed = false

    def id? : String?
      connection.query_one?("SELECT guild_id FROM fuel_accounts WHERE ns=$1 AND id=$2", @namespace, @actor, as: String?)
    end

    def id : String
      id? || raise Error.new("not_in_guild")
    end

    def create(initial : JSON::Any) : String
      require_free_seat
      encoded = initial.to_json
      Fuel.check(encoded.bytesize <= 65536, "too_large")
      key = Fuel.id
      connection.exec("INSERT INTO fuel_guilds(ns,id,state) VALUES($1,$2,$3::jsonb)", @namespace, key, encoded)
      set_membership(key)
      key
    end

    def join(key : String) : Nil
      require_free_seat
      Fuel.key(key)
      lock(key)
      @changed = true
      Fuel.check(count_members(key) < 6, "guild_full")
      set_membership(key)
    end

    def leave : Nil
      Fuel.check(!@changed, "membership_changed")
      key = id
      lock(key)
      set_membership(nil)
      connection.exec("DELETE FROM fuel_guilds WHERE ns=$1 AND id=$2", @namespace, key) if count_members(key) == 0
    end

    def size : Int32
      key = id
      lock(key)
      count_members(key)
    end

    def member?(account : String) : Bool
      key = id
      lock(key)
      connection.query_one("SELECT EXISTS (SELECT 1 FROM fuel_accounts WHERE ns=$1 AND guild_id=$2 AND id=$3)", @namespace, key, account, as: Bool)
    end

    def state : JSON::Any
      JSON.parse(connection.query_one("SELECT state::text FROM fuel_guilds WHERE ns=$1 AND id=$2 FOR UPDATE", @namespace, id, as: String))
    end

    def save(state : JSON::Any) : Nil
      encoded = state.to_json
      Fuel.check(encoded.bytesize <= 65536, "too_large")
      connection.exec("UPDATE fuel_guilds SET state=$3::jsonb WHERE ns=$1 AND id=$2", @namespace, id, encoded)
    end

    private def require_free_seat
      Fuel.check(!@changed, "membership_changed")
      Fuel.check(id?.nil?, "already_in_guild")
    end

    private def set_membership(key : String?)
      connection.exec("UPDATE fuel_accounts SET guild_id=$3 WHERE ns=$1 AND id=$2", @namespace, @actor, key)
      @changed = true
    end

    private def lock(key)
      Fuel.check(!connection.query_one?("SELECT id FROM fuel_guilds WHERE ns=$1 AND id=$2 FOR UPDATE", @namespace, key, as: String).nil?, "guild_missing")
    end

    private def count_members(key)
      connection.query_one("SELECT count(*)::int FROM fuel_accounts WHERE ns=$1 AND guild_id=$2", @namespace, key, as: Int32)
    end
  end
end
