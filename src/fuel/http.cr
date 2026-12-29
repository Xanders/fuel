require "http/server"
require "http/web_socket"

module Fuel
  class Handler
    include HTTP::Handler
    @tokens : EventTokens
    @stopping = Channel(Nil).new
    @polls = Set(String).new
    @sockets : SocketServer
    @mutex = Mutex.new
    getter chat : Chat
    getter prefix : String
    property accepting : Proc(Bool) = -> { true }

    def close
      @stopping.close
      @sockets.close
    end

    def closed? : Bool
      @sockets.closed? && @sockets.budget.active == 0
    end

    def initialize(@store : Store, @sessions : Sessions, @origins : Array(String), @analytics : Questmetry? = nil,
                   censor = Censor.new([] of String), persisted_chat = [] of String,
                   @guild_access : Proc(String, String, Bool) = ->(actor : String, guild : String) { false },
                   @deletion_hook : Proc(DB::Connection, String, Nil)? = nil,
                   @account_rules : AccountRules? = nil, @prefix : String = "/fuel/v1",
                   @leaderboard_reader : LeaderboardReader? = nil, *, socket_interval : Time::Span = 100.milliseconds)
      Fuel.check(@prefix.matches?(/\A(?:\/[a-zA-Z0-9_-]+)+\z/), "invalid_prefix")
      @tokens = EventTokens.new(@store.namespace, @store.digest("event-signing-key", @prefix))
      @sockets = SocketServer.new(@origins, interval: socket_interval)
      names = ->(actor : String, state : JSON::Any) { @account_rules.try(&.display_name(actor, state)) || actor }
      @chat = Chat.new(censor: censor, store: @store, persist: persisted_chat, display_name: names) do |actor, kind, target|
        kind == "global" || (kind == "session" && @sessions.get(target).member?(actor)) || (kind == "guild" && @guild_access.call(actor, target))
      end
    end

    def call(context : HTTP::Server::Context)
      response = context.response
      response.content_type = "application/json"
      response.headers["Cache-Control"] = "no-store"
      response.headers["X-Content-Type-Options"] = "nosniff"
      check_origin(context)
      path = api_path(context)
      if path == "/health"
        reply(context, Fuel.json({version: VERSION}))
        return
      end
      Fuel.check(context.request.headers["X-Fuel-Version"]?.in?(nil, "1"), "unsupported_version")
      Fuel.check(!@store.pair_mode.disabled?, "forbidden") if path == "/fuel/v1/auth/pair" || path.starts_with?("/fuel/v1/auth/pair/")
      if match = path.match(/\A\/fuel\/v1\/sessions\/([^\/]+)\/events\z/)
        Fuel.check(context.request.method == "GET", "not_found")
        poll(context, match[1])
        return
      end
      unless @accepting.call
        session_mutation = path.starts_with?("/fuel/v1/sessions/") && context.request.method == "POST"
        allowed = context.request.method == "GET" || path == "/fuel/v1/auth/event-token" || path.in?("/fuel/v1/analytics/enabled", "/fuel/v1/auth/delete/status") || session_mutation
        Fuel.check(allowed, "maintenance")
      end
      if path == "/fuel/v1/auth/delete/status" && context.request.method == "POST"
        data = body(context)
        result = @store.deletion_status(data["proof"].as_s, data["account_id"].as_s)
        if result["status"].as_s == "deleted"
          @sessions.remove_account(data["account_id"].as_s)
          @chat.remove_account(data["account_id"].as_s)
          clear_deleted_cookies(context, result)
        end
        reply(context, result)
        return
      end
      if ["/fuel/v1/auth/prepare", "/fuel/v1/auth/pair/prepare"].includes?(path) && context.request.method == "GET"
        slot = path.ends_with?("pair/prepare") ? "__Host-fuel-candidate" : "__Host-fuel"
        if slot == "__Host-fuel-candidate" && @store.pair_mode.basic?
          Fuel.check(context.request.query_params["flow"]? == "basic-v1", "transfer_update_required")
        end
        existing = read_credential(context, slot)
        credential = existing || Credential.new(Fuel.id, Random::Secure.hex(32))
        if slot == "__Host-fuel-candidate"
          renew = context.request.query_params["new"]? == "true"
          begin
            status = @store.pair_status(credential, terminal: context.request.query_params["flow"]? == "basic-v1")["status"].as_s
            retained = [read_credential(context).try(&.id), read_credential(context, "__Host-fuel-previous").try(&.id)]
            renew ||= ["expired", "cancelled", "retired"].includes?(status) || status == "linked" && retained.includes?(credential.id)
          rescue error : Fuel::Error
            raise error unless ["unauthorized", "invalid_code"].includes?(error.code)
          end
          credential = Credential.new(Fuel.id, Random::Secure.hex(32)) if renew
        elsif existing && context.request.query_params["new"]? == "true"
          begin
            @store.authenticate(existing)
          rescue error : Fuel::Error
            raise error unless error.code == "unauthorized"
            credential = Credential.new(Fuel.id, Random::Secure.hex(32))
          end
        end
        cookie(context, credential, slot) if existing.nil? || credential.id != existing.id
        reply(context, Fuel.json({status: "prepared"}))
        return
      end
      data = context.request.method == "POST" ? body(context) : JSON.parse("{}")
      if path == "/fuel/v1/auth/pair/activate" && context.request.method == "POST" && @store.pair_mode.basic?
        # A cached legacy SDK treats any unknown selection intent as activation
        # and clears it on a 4xx. Preserve that journal for the new client.
        Fuel.check(data.as_h.has_key?("from"), "maintenance")
      end
      if path == "/fuel/v1/auth/selection" && context.request.method == "GET"
        current = read_credential(context)
        previous = read_credential(context, "__Host-fuel-previous")
        candidate = read_credential(context, "__Host-fuel-candidate")
        selection = ->(proof : Credential?, current_slot : Bool) do
          if proof
            begin
              Fuel.json({binding_id: proof.id, account_id: @store.authenticate(proof)})
            rescue error : Error
              raise error unless error.code == "unauthorized"
              # Keep rejected active proof: clearing it turns a later ordinary
              # prepare/bootstrap into an unintended replacement guest.
              current_slot ? Fuel.json({binding_id: proof.id, account_id: nil}) : JSON.parse("null")
            end
          else
            JSON.parse("null")
          end
        end
        reply(context, Fuel.json({current: selection.call(current, true), previous: selection.call(previous, false), candidate_id: candidate.try(&.id)}))
        return
      elsif path == "/fuel/v1/auth/switch" && context.request.method == "POST"
        current = read_credential(context)
        target = data["to"].as_s
        Fuel.key(target)
        if current.try(&.id) == target
          account = @store.authenticate(current.not_nil!)
        else
          Fuel.check(data["from"].as_s? == current.try(&.id), "conflict")
          previous = read_credential(context, "__Host-fuel-previous") || raise Error.new("unauthorized")
          Fuel.check(previous.id == target, "conflict")
          account = @store.authenticate(previous)
          cookie(context, current, "__Host-fuel-previous") if current
          cookie(context, previous)
        end
        reply(context, Fuel.json({account_id: account}))
        return
      end
      candidate_path = ["/fuel/v1/auth/pair/request", "/fuel/v1/auth/pair/status", "/fuel/v1/auth/pair/activate", "/fuel/v1/auth/pair/redeem", "/fuel/v1/auth/pair/abandon"].includes?(path)
      slot = candidate_path ? "__Host-fuel-candidate" : "__Host-fuel"
      credential = read_credential(context, slot) || raise Error.new("unauthorized")
      if path == "/fuel/v1/auth/pair/status" && (target = context.request.query_params["target_id"]?)
        Fuel.check(target == credential.id, "selection_changed")
      end
      if path == "/fuel/v1/auth/pair/activate" && context.request.method == "POST"
        Fuel.check(data["target_id"].as_s == credential.id, "conflict")
        current = read_credential(context)
        check_pair_selection(data, credential, current) if data.as_h.has_key?("from")
        account = @store.authenticate(credential)
        select_pair_cookie(context, credential, current)
        reply(context, Fuel.json({account_id: account}))
        return
      end
      if path == "/fuel/v1/stream"
        stream(context, credential)
        return
      end
      address = context.request.remote_address
      source = address.is_a?(Socket::IPAddress) ? address.address : "unknown"
      result = if path == "/fuel/v1/auth/bootstrap" && context.request.method == "POST"
                 Fuel.json({account_id: @store.bootstrap(credential, source)})
               elsif path == "/fuel/v1/auth/pair/request" && context.request.method == "POST"
                 @store.request_pair(data["code"].as_s, credential, source)
               elsif path == "/fuel/v1/auth/pair/redeem" && context.request.method == "POST"
                 browser = !context.request.headers.has_key?("Authorization")
                 previous = read_credential(context) if browser
                 check_pair_selection(data, credential, previous) if browser
                 redeemed = @store.redeem_pair(data["code"].as_s, credential, source)
                 select_pair_cookie(context, credential, previous) if browser
                 redeemed
               elsif path == "/fuel/v1/auth/pair/status" && context.request.method == "GET"
                 @store.pair_status(credential, terminal: !target.nil?)
               elsif path == "/fuel/v1/auth/pair/abandon" && context.request.method == "POST"
                 Fuel.check(data["target_id"]? == credential.id, "selection_changed")
                 @store.abandon_pair(credential, source)
               else
                 dispatch(context, credential, data)
               end
      session_parts = path.split('/')
      if session_parts.size >= 5 && session_parts[1..3] == ["fuel", "v1", "sessions"] && session_parts[4] != "mine" && !path.ends_with?("/leave")
        @sessions.get(session_parts[4]).persist_result(@store, credential, @analytics)
      end
      reply(context, result)
    rescue error : Error
      code = error.code == "rate_limit" ? "rate_limited" : error.code
      context.response.headers["Connection"] = "close" if error.code == "too_large"
      context.response.status_code = case code
                                     when "unauthorized", "invalid_event_token", "event_token_expired"                                        then 401
                                     when "forbidden"                                                                                         then 403
                                     when "not_found"                                                                                         then 404
                                     when "too_large"                                                                                         then 413
                                     when "capacity", "rate_limited", "poll_active"                                                           then 429
                                     when "pending_result"                                                                                    then context.request.path == "#{@prefix}/actions" ? 503 : 400
                                     when "maintenance", "saving_backlog"                                                                     then 503
                                     when "conflict", "revision_conflict", "session_lost", "session_ended", "stale_input", "stale_connection" then 409
                                     else                                                                                                          400
                                     end
      context.response.print({wire_version: 1, error: code}.to_json)
    rescue JSON::ParseException | TypeCastError | KeyError | ArgumentError | OverflowError
      context.response.status_code = 400
      context.response.print({wire_version: 1, error: "invalid_request"}.to_json)
    rescue
      context.response.status_code = 503
      context.response.print({wire_version: 1, error: "unavailable"}.to_json)
    end

    private def dispatch(context, credential, data) : JSON::Any
      actor = @store.authenticate(credential)
      context.response.headers["X-Fuel-Account"] = actor
      Fuel.check(context.request.headers["X-Fuel-Expected-Account"]?.in?(nil, actor), "selection_changed")
      @sockets.limiter.check("http:#{actor}", 1200, 60)
      path = api_path(context).sub("/fuel/v1/", "")
      parts = path.split('/')
      method = context.request.method
      if method == "GET" && path == "account"
        return @store.account(credential, @account_rules || raise Error.new("not_configured"))
      elsif method == "POST" && path == "actions"
        return @store.execute(credential, data["id"].as_s, data["action"].as_s, data["payload"], (@account_rules || raise Error.new("not_configured")), @analytics, sessions: @sessions)
      elsif method == "GET" && path == "operations"
        return Fuel.json(@store.operations(credential, context.request.query_params["after"]?, context.request.query_params["limit"]?.try(&.to_i) || 100, context.request.query_params["terminal"]? == "true"))
      elsif method == "GET" && parts.size == 2 && parts[0] == "operations"
        return @store.operation(credential, parts[1])
      elsif method == "GET" && path == "sessions/mine"
        return Fuel.json(@sessions.mine(actor))
      elsif method == "POST" && path == "auth/event-token"
        return @store.with_accounts(credential, [] of String, @account_rules) do |_, owner, profiles, preferences|
          Fuel.check(owner == actor, "selection_changed")
          room = @sessions.get(data["session_id"].as_s)
          room.preference(owner, preferences[owner])
          stream = room.event_stream(owner, profiles[owner])
          @tokens.issue(owner, credential.id, room, stream)
        end
      end
      if method == "POST" && path == "auth/pair"
        return @store.issue_pair(credential, supports_basic: data["flow"]? == "basic-v1")
      elsif method == "POST" && path == "auth/pair/approve"
        return @store.approve_pair(credential, data["id"].as_s)
      elsif method == "GET" && path == "auth/pair/pending"
        return Fuel.json(@store.pending_pairs(credential))
      elsif method == "GET" && path == "auth/pair/issued"
        return @store.issued_pair(credential, context.request.query_params["id"])
      elsif method == "POST" && path == "auth/pair/cancel"
        @store.cancel_pair(credential, data["id"].as_s)
        return Fuel.json({status: "cancelled"})
      elsif method == "GET" && path == "auth/bindings"
        return Fuel.json(@store.bindings(credential))
      elsif method == "POST" && path == "auth/revoke"
        @store.revoke(credential, data["id"].as_s, data["confirmed_last"]?.try(&.as_bool) || false)
        return Fuel.json({status: "revoked"})
      elsif method == "GET" && path == "progress"
        return @store.progress(credential)
      elsif method == "POST" && path.in?("auth/delete", "auth/delete/with-transfer")
        account = @store.authenticate(credential)
        abandon = if path == "auth/delete/with-transfer"
                    candidate_id = data["abandon_candidate_id"].as_s
                    if context.request.headers.has_key?("Authorization")
                      Credential.new(candidate_id, data["abandon_candidate_secret"].as_s)
                    else
                      candidate = read_credential(context, "__Host-fuel-candidate")
                      Fuel.check(candidate.try(&.id) == candidate_id, "selection_changed")
                      candidate
                    end
                  end
        result = @store.delete_account(credential, data["confirmed"].as_bool, data["proof"].as_s, data["account_id"].as_s, abandon: abandon) { |c, owner| @deletion_hook.try(&.call(c, owner)) }
        @sessions.remove_account(account)
        @chat.remove_account(account)
        clear_deleted_cookies(context, result)
        return result
      elsif method == "POST" && path == "analytics/events"
        analytics = @analytics || raise Error.new("not_configured")
        status = analytics.capture_client(credential, data["id"].as_s, data["name"].as_s,
          data["session"].as_s, data["properties"], data["revision"].as_s.to_i64)
        return Fuel.json({status: status})
      elsif method == "POST" && path == "analytics/enabled"
        account = @store.authenticate(credential)
        revision = @store.analytics_enabled(credential, data["enabled"].as_bool)
        @sessions.preference(account, revision)
        return Fuel.json({status: "updated", enabled: data["enabled"], revision: revision.to_s})
      elsif method == "GET" && path == "chat/mutes"
        return Fuel.json(@chat.muted(credential))
      elsif method == "POST" && path == "chat/mute"
        @chat.set_muted(credential, data["target"].as_s, data["muted"].as_bool)
        return Fuel.json({status: "updated"})
      elsif method == "POST" && path == "chat/report"
        @chat.report(credential, data["kind"].as_s, data["target"].as_s, data["message_id"].as_s, data["reason"].as_s)
        return Fuel.json({status: "reported"})
      end
      candidates = path == "match" ? @sessions.match_candidates(data["mode"].as_s) : [] of String
      @store.with_accounts(credential, candidates, @account_rules) do |connection, actor, profiles, preferences|
        @store.limit("request:#{actor}", 1200, 60, connection)
        progress = profiles[actor]
        case {method, path}
        when {"POST", "sessions"}
          room = @sessions.create(actor, data["mode"].as_s, data["capacity"]?.try(&.as_i) || 2, data["public"]?.try(&.as_bool) || false, data["late_join"]?.try(&.as_bool) != false, progress: progress, preferences: preferences)
          Fuel.json({session_id: room.id, epoch: room.epoch, code: room.code})
        when {"GET", "sessions"}
          Fuel.json(@sessions.list(context.request.query_params["mode"]? || "duel"))
        when {"POST", "join"}
          room = if code = data["code"]?
                   @sessions.join_code(actor, code.as_s, progress: progress, preferences: preferences)
                 else
                   id = data["session_id"].as_s
                   Fuel.check(!@sessions.get(id).listing.nil?, "forbidden")
                   @sessions.join(actor, id, progress: progress, preferences: preferences)
                 end
          room.snapshot(actor, progress: progress)
        when {"POST", "match"}
          @sessions.match(actor, data["mode"].as_s, data["ticket_id"]?.try(&.as_s) || "default", profiles: profiles, preferences: preferences)
        when {"POST", "match/cancel"}
          @sessions.cancel_match(actor, data["mode"].as_s, data["ticket_id"]?.try(&.as_s) || "default")
        when {"POST", "chat"}
          @store.limit("chat:#{actor}", 8, 60, connection)
          @chat.post(actor, data["kind"].as_s, data["target"].as_s, data["text"].as_s, progress)
        when {"GET", "chat"}
          Fuel.json(@chat.history(actor, context.request.query_params["kind"], context.request.query_params["target"]? || ""))
        else
          if parts.size == 3 && parts[0] == "leaderboards" && parts[2] == "page" && method == "GET"
            board = parts[1]
            limit = context.request.query_params["limit"]?.try(&.to_i) || 100
            Fuel.key(board)
            Fuel.check((1..100).includes?(limit), "invalid_limit")
            page = @leaderboard_reader.try(&.call(connection, @store.namespace, actor, board, limit)) || @store.leaderboard_page(connection, actor, board, limit)
            Fuel.check(page.to_json.bytesize <= 65536, "too_large")
            page
          elsif parts.size == 2 && parts[0] == "leaderboards" && method == "GET"
            Fuel.json(@store.leaderboard(parts[1], context.request.query_params["limit"]?.try(&.to_i) || 100))
          elsif parts.size == 2 && parts[0] == "ratings" && method == "GET"
            Fuel.json(@store.ratings(parts[1], context.request.query_params["metric"]? || "wins", context.request.query_params["hours"]?.try(&.to_i) || 24))
          elsif parts.size == 2 && parts[0] == "sessions" && method == "GET"
            room = @sessions.get(parts[1])
            room.preference(actor, preferences[actor])
            room.snapshot(actor, progress: progress)
          elsif parts.size == 3 && parts[0] == "sessions" && method == "POST"
            room = @sessions.get(parts[1])
            room.preference(actor, preferences[actor])
            Fuel.check(@accepting.call || @sessions.active?(room), "maintenance")
            case parts[2]
            when "commands"
              room.command(actor, data["epoch"].as_s, data["id"].as_s, data["revision"].as_s.to_i64, data["action"], progress: progress)
            when "ready"
              room.ready(actor, progress: progress)
              room.snapshot(actor, progress: progress)
            when "leave"
              room.leave(actor)
              Fuel.json({status: "left"})
            else
              raise Error.new("not_found")
            end
          else
            raise Error.new("not_found")
          end
        end
      end
    end

    private def poll(context, session) : Nil
      grant = @tokens.verify(context.request.headers["Authorization"]? || "")
      Fuel.check(grant.room == session, "invalid_event_token")
      actor = grant.actor
      context.response.headers["X-Fuel-Account"] = actor
      Fuel.check(context.request.headers["X-Fuel-Expected-Account"]?.in?(nil, actor), "selection_changed")
      @sockets.limiter.check("http:#{actor}", 1200, 60)
      epoch = context.request.query_params["epoch"]? || ""
      Fuel.check(epoch.empty? || epoch == grant.epoch, "session_lost")
      @mutex.synchronize do
        Fuel.check(!@polls.includes?(grant.binding), "poll_active")
        Fuel.check(@polls.size < 256, "capacity")
        @polls.add(grant.binding)
      end
      begin
        Fuel.check(!@stopping.closed?, "maintenance")
        cursor = context.request.query_params["cursor"]?
        result = @sessions.get(session).event_read(grant, cursor, admission: true)
        if result.is_a?(Channel(Nil))
          remaining = grant.expires - Time.utc
          Fuel.check(remaining > Time::Span.zero, "event_token_expired")
          select
          when result.receive?
          when @stopping.receive?
          when timeout(Math.min(15.seconds, remaining))
          end
          Fuel.check(!@stopping.closed?, "maintenance")
          Fuel.check(Time.utc < grant.expires, "event_token_expired")
          result = @sessions.get(session).event_read(grant, nil, admission: false)
        end
        payload = {wire_version: 1, data: result.as(JSON::Any)}.to_json
        Fuel.check(Time.utc < grant.expires, "event_token_expired")
        context.response.print(payload)
      ensure
        @mutex.synchronize { @polls.delete(grant.binding) }
      end
    end

    private def body(context) : JSON::Any
      Fuel.check((context.request.content_length || 0) <= 65536, "too_large")
      memory = IO::Memory.new
      if input = context.request.body
        IO.copy(input, memory, 65537)
      end
      Fuel.check(memory.size <= 65536, "too_large")
      JSON.parse(memory.empty? ? "{}" : memory.to_s)
    end

    private def reply(context, result)
      context.response.print({wire_version: 1, data: result}.to_json)
    end

    private def check_origin(context)
      Fuel.check(context.request.headers["Sec-Fetch-Site"]?.in?(nil, "same-origin", "none"), "forbidden")
      origin = context.request.headers["Origin"]?
      Fuel.check(@origins.includes?(origin), "forbidden") if origin
      if context.request.headers["Cookie"]? && context.request.method != "GET"
        Fuel.check(!origin.nil? && @origins.includes?(origin), "forbidden")
      end
      if context.request.path == "#{@prefix}/stream" && context.request.headers["Cookie"]?
        Fuel.check(!origin.nil? && @origins.includes?(origin), "forbidden")
      end
    end

    private def read_credential(context, slot = "__Host-fuel") : Credential?
      if header = context.request.headers["Authorization"]?
        Fuel.check(header.starts_with?("Fuel "), "unauthorized")
        parts = header[5..].split(':', 2)
        Fuel.check(parts.size == 2, "unauthorized")
        return Credential.new(parts[0], parts[1])
      end
      if value = context.request.cookies[cookie_name(slot)]?.try(&.value)
        parts = value.split(':', 2)
        Fuel.check(parts.size == 2, "unauthorized")
        Credential.new(parts[0], parts[1])
      end
    end

    private def cookie(context, credential, slot = "__Host-fuel")
      context.response.headers.add("Set-Cookie", "#{cookie_name(slot)}=#{credential.id}:#{credential.secret}; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=34560000")
    end

    private def select_pair_cookie(context, credential : Credential, previous : Credential?)
      cookie(context, previous, "__Host-fuel-previous") if previous && previous.id != credential.id
      cookie(context, credential)
    end

    private def check_pair_selection(data : JSON::Any, target : Credential, current : Credential?)
      Fuel.check(data["target_id"]? == target.id && data.as_h.has_key?("from"), "selection_changed")
      Fuel.check(current.try(&.id) == data["from"].as_s? || current.try(&.id) == target.id, "selection_changed")
    end

    private def clear_deleted_cookies(context, result : JSON::Any)
      removed = result["removed_bindings"].as_a.map(&.as_s)
      ["__Host-fuel", "__Host-fuel-previous", "__Host-fuel-candidate"].each do |slot|
        name = cookie_name(slot)
        if value = context.request.cookies[name]?.try(&.value)
          if removed.includes?(value.split(':', 2).first)
            clear_cookie(context, slot)
          end
        end
      end
    end

    private def clear_cookie(context, slot : String)
      context.response.headers.add("Set-Cookie", "#{cookie_name(slot)}=; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=0")
    end

    private def cookie_name(slot : String) : String
      slot.sub("__Host-fuel", "__Host-fuel-#{Digest::SHA256.hexdigest(@store.namespace)}")
    end

    private def api_path(context) : String
      path = context.request.path
      return path if path == "/health"
      Fuel.check(path.starts_with?("#{@prefix}/"), "not_found")
      "/fuel/v1/" + path[(@prefix.size + 1)..]
    end

    private def stream(context, credential)
      session = context.request.query_params["session_id"]
      @sockets.upgrade(context) do |_|
        SessionSocketPeer.new(@store, @sessions, credential, session, @sockets.limiter, @analytics, @account_rules, @accepting, context.request.query_params["account_id"]?).as(SocketPeer)
      end
    end
  end
end
