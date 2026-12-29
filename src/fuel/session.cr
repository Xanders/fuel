require "./event_tokens"

module Fuel
  record GameResult, board : String, score : Int64, name : String, progress : JSON::Any, outcome : String? = nil
  record SessionContext, id : String, epoch : String, mode : String, actor : String, progress : JSON::Any
  record ModePolicy, capacity : Int32, public : Bool = false, late_join : Bool = true,
    shared : Bool = false, exclusive : Bool = true, start_immediately : Bool = false

  class SessionPresence
    def initialize(members : Array(String), connections : Hash(String, String))
      @members = members.dup
      @connections = connections.dup
    end

    def members : Array(String)
      @members.dup
    end

    def connected : Array(String)
      @members.select { |actor| connected?(actor) }
    end

    def connected?(actor : String) : Bool
      @connections.has_key?(actor)
    end

    def generation(actor : String) : String?
      @connections[actor]?
    end
  end

  abstract class Rules
    abstract def initial : JSON::Any
    abstract def apply(state : JSON::Any, actor : String, action : JSON::Any) : JSON::Any
    abstract def project(state : JSON::Any, actor : String) : JSON::Any

    def initial(context : SessionContext) : JSON::Any
      initial
    end

    def join(state : JSON::Any, actor : String, progress : JSON::Any) : JSON::Any
      state
    end

    def join(state : JSON::Any, actor : String, progress : JSON::Any, events : SessionEvents) : JSON::Any
      join(state, actor, progress)
    end

    def leave(state : JSON::Any, actor : String) : JSON::Any
      state
    end

    def leave(state : JSON::Any, actor : String, events : SessionEvents) : JSON::Any
      leave(state, actor)
    end

    def apply(state : JSON::Any, actor : String, action : JSON::Any, events : SessionEvents) : JSON::Any
      apply(state, actor, action)
    end

    def apply(state : JSON::Any, actor : String, action : JSON::Any, presence : SessionPresence, events : SessionEvents) : JSON::Any
      apply(state, actor, action, events)
    end

    def authorize(state : JSON::Any, actor : String, progress : JSON::Any) : Nil
    end

    def retain_idle_member?(state : JSON::Any, actor : String, presence : SessionPresence) : Bool
      false
    end

    def finished?(state : JSON::Any) : Bool
      false
    end

    def tick?(state : JSON::Any, presence : SessionPresence) : Bool
      true
    end

    def tick(state : JSON::Any, dt : Time::Span) : JSON::Any
      state
    end

    def tick(state : JSON::Any, dt : Time::Span, events : SessionEvents) : JSON::Any
      tick(state, dt)
    end

    def tick(state : JSON::Any, dt : Time::Span, presence : SessionPresence, events : SessionEvents) : JSON::Any
      tick(state, dt, events)
    end

    def result(state : JSON::Any, actor : String) : GameResult?
      nil
    end

    def effects(state : JSON::Any, now : Int64) : Array(Effect)
      [] of Effect
    end

    def acknowledge(state : JSON::Any, effect : Effect, receipt : JSON::Any) : JSON::Any
      state
    end
  end

  abstract class RealtimeRules < Rules
    abstract def latest_input?(actor : String, action : JSON::Any) : Bool
    abstract def tick_with_inputs(state : JSON::Any, dt : Time::Span, presence : SessionPresence, latest : Hash(String, JSON::Any), events : SessionEvents) : JSON::Any
  end

  module Invite
    ALPHABET = "ACDEFHJKMNPRTUVWXY34679"

    def self.code : String
      String.build { |io| 6.times { io << ALPHABET[Random::Secure.rand(ALPHABET.size)] } }
    end

    def self.normalize(value : String) : String
      Fuel.check(value.ascii_only? && value.bytesize <= 30, "invalid_code")
      result = value.upcase.delete(" -")
      Fuel.check(result.size == 6 && result.each_char.all? { |c| ALPHABET.includes?(c) }, "invalid_code")
      result
    end

    def self.link(base : String, code : String) : String
      uri = URI.parse(base)
      Fuel.check(uri.scheme == "https" && !uri.host.nil? && uri.user.nil? && uri.query.nil? && uri.fragment.nil?, "invalid_link")
      "#{base}?invite=#{normalize(code)}"
    end
  end

  class Room
    def self.valid_capacity?(capacity : Int32, shared : Bool)
      capacity >= 1 && capacity <= (shared ? 50 : 32)
    end

    getter id = Fuel.id
    getter epoch = Fuel.id
    getter code = Invite.code
    getter mode : String
    getter capacity : Int32
    getter public : Bool
    getter created_at = Time.instant
    @members : Array(String)
    @state : JSON::Any
    @visible = {} of String => String
    @view_revisions = {} of String => Int64
    @receipts = {} of Tuple(String, String) => Tuple(String, JSON::Any)
    @admission_floor = 0_i64
    @connections = {} of String => String
    @sequences = {} of String => Int64
    @latest_inputs = {} of String => JSON::Any
    @ready = Set(String).new
    @results = {} of String => GameResult
    @result_revisions = {} of String => Int64
    @settled = Set(String).new
    @ended = false
    @started = false
    @pending = [] of Effect
    @effect_inflight = false
    @effect_retry_at : Time::Instant?
    @effect_error : String?
    @backlog = false
    @receipt_sequences = {} of String => Int64
    @receipt_log = {} of String => Array(JSON::Any)
    @analytics_revisions = {} of String => Int64
    @milestones = Set(String).new
    @events = [] of SessionEvent
    @activity = {} of String => Time::Instant
    @mutex = Mutex.new

    def initialize(@rules : Rules, owner : String, @mode : String, @capacity : Int32, @public : Bool, @receipt_limit = 256, @late_join = true, @effect_limit = 1024, @event_limit = 64, progress : JSON::Any = JSON.parse("{}"), start_immediately : Bool = false, preferences = {} of String => Int64, @shared : Bool = false)
      Fuel.key(mode)
      Fuel.check(Room.valid_capacity?(capacity, @shared) && receipt_limit > 0 && effect_limit > 0 && event_limit > 0, "invalid_capacity")
      @members = [owner]
      @analytics_revisions = preferences.select { |actor, _| actor == owner }
      @state = @rules.initial(SessionContext.new(@id, @epoch, @mode, owner, progress))
      events = SessionEvents.new(Time.utc.to_unix)
      publish_candidate(@rules.join(JSON.parse(@state.to_json), owner, progress, events), facts: events.facts)
      @started = start_immediately
      remember(owner)
    end

    def member?(actor : String) : Bool
      @mutex.synchronize { @members.includes?(actor) && !@ended }
    end

    def members : Array(String)
      @mutex.synchronize { @members.dup }
    end

    def preference(actor : String, revision : Int64)
      @mutex.synchronize { @analytics_revisions[actor] = revision if @members.includes?(actor) }
    end

    def join(actors : Array(String), profiles = {} of String => JSON::Any, preferences = {} of String => Int64)
      @mutex.synchronize do
        Fuel.check(!@ended, "session_ended")
        additions = actors.uniq.reject { |a| @members.includes?(a) }
        Fuel.check(@late_join || !@started, "not_joinable")
        Fuel.check(@members.size + additions.size <= @capacity, "full")
        Fuel.check(@view_revisions.size + additions.count { |a| !@view_revisions.has_key?(a) } <= 1024, "capacity")
        candidate = JSON.parse(@state.to_json)
        events = SessionEvents.new(Time.utc.to_unix)
        additions.each { |actor| candidate = @rules.join(candidate, actor, profiles[actor]? || JSON.parse("{}"), events) }
        publish_candidate(candidate, additions: additions, preferences: preferences.select { |actor, _| additions.includes?(actor) }, facts: events.facts)
        @members.concat(additions)
        additions.each { |actor| remember(actor) }
      end
    end

    def leave(actor : String, force = false)
      @mutex.synchronize { leave_unlocked(actor, force) }
    end

    private def leave_unlocked(actor : String, force = false)
      Fuel.check(force || @pending.empty? && (!@results.has_key?(actor) || @settled.includes?(actor)), "pending_result")
      return unless @members.includes?(actor)
      events = SessionEvents.new(Time.utc.to_unix)
      candidate = @rules.leave(JSON.parse(@state.to_json), actor, events)
      if force
        if @pending.first?.try(&.actor) == actor
          @effect_inflight = false
          @effect_error = nil
        end
        @pending.reject! { |effect| effect.actor == actor }
        @state = candidate
      else
        publish_candidate(candidate, excluding: actor, force: true, facts: events.facts)
      end
      @streams.delete(actor)
      @changes.delete(actor).try(&.close)
      @members.delete(actor)
      @activity.delete(actor)
      @connections.delete(actor)
      @sequences.delete(actor)
      @latest_inputs.delete(actor)
      @ready.delete(actor)
      @visible.delete(actor)
      @receipt_log.delete(actor)
      if @shared && @late_join
        # Viewer revisions advance at least once per receipt. Reserve a new
        # range for both counters without publishing a former viewer's exact count.
        previous = @view_revisions.delete(actor).not_nil!
        stride = 1_000_000_i64
        @admission_floor = Math.max(@admission_floor, (previous // stride + 1) * stride)
        @receipt_sequences.delete(actor)
        @receipts.reject! { |key, _| key[0] == actor }
      end
      @analytics_revisions.delete(actor)
      @result_errors.delete(actor)
      @results.delete(actor)
      @result_revisions.delete(actor)
      @settled.delete(actor)
      @ended = true if @members.empty?
      if force
        # Account removal must take effect even if one remaining projection fails.
        @visible.clear
        @members.each { |viewer| advance(viewer) }
      end
    end

    def disconnect(actor : String, generation : String)
      @mutex.synchronize do
        if @connections[actor]? == generation
          @connections.delete(actor)
          reset_input(actor)
          @activity[actor] = Time.instant
        end
      end
    end

    def expire_idle(timeout : Time::Span)
      @mutex.synchronize do
        @activity.keys.each do |actor|
          next if Time.instant - @activity[actor] < timeout
          next if !@connections.has_key?(actor) && !@connections.empty? &&
                  @rules.retain_idle_member?(JSON.parse(@state.to_json), actor, SessionPresence.new(@members, @connections))
          begin
            leave_unlocked(actor)
          rescue error : Error
            raise error unless error.code.in?("pending_result", "saving_backlog")
          end
        end
      end
    end

    def ready(actor : String, progress : JSON::Any? = nil)
      @mutex.synchronize do
        authorize(actor, progress)
        unless @ready.includes?(actor)
          @ready.add(actor)
          @view_revisions.each_key { |member| advance(member) }
          @started = true if @members.size == @capacity && @ready.size == @capacity
        end
      end
    end

    def listing : JSON::Any?
      @mutex.synchronize do
        if @public && !@ended && @members.size < @capacity && (@late_join || !@started)
          Fuel.json({id: @id, mode: @mode, capacity: @capacity, players: @members.size})
        end
      end
    end

    # A stream lives for exactly one admission. Multiple bindings can wait
    # on the same edge. Closing the channel wakes all without queued snapshots.
    @streams = {} of String => String
    @changes = {} of String => Channel(Nil)

    private def advance(actor)
      @view_revisions[actor] += 1
      @changes.delete(actor).try(&.close)
    end

    def retire_streams
      @mutex.synchronize do
        @streams.clear
        @changes.each_value(&.close)
        @changes.clear
      end
    end

    def event_stream(actor : String, progress : JSON::Any) : String
      @mutex.synchronize do
        authorize(actor, progress, refresh_activity: false)
        @streams[actor]? || raise Error.new("session_lost")
      end
    end

    def event_read(grant : EventTokens::Grant, cursor : String?, admission : Bool) : JSON::Any | Channel(Nil)
      @mutex.synchronize do
        actor = grant.actor
        Fuel.check(grant.room == @id && grant.epoch == @epoch && @streams[actor]? == grant.stream, "session_lost")
        @activity[actor] = Time.instant if admission
        if cursor == @view_revisions[actor].to_s
          @changes[actor] ||= Channel(Nil).new
        else
          view(actor)
        end
      end
    end

    def snapshot(actor : String, generation : String? = nil, progress : JSON::Any? = nil, refresh_activity : Bool = true) : JSON::Any
      @mutex.synchronize do
        authorize(actor, progress, refresh_activity, generation)
        view(actor)
      end
    end

    def socket_frame(actor : String, generation : String, progress : JSON::Any) : String
      @mutex.synchronize do
        authorize(actor, progress, generation: generation)
        {wire_version: 1, account_id: actor, generation: generation, data: view_fields(actor)}.to_json
      end
    end

    def check(actor : String, generation : String?, progress : JSON::Any) : Nil
      @mutex.synchronize do
        authorize(actor, progress, generation: generation)
      end
    end

    def command(actor : String, epoch : String, command_id : String, revision : Int64, action : JSON::Any, progress : JSON::Any? = nil) : JSON::Any
      Fuel.key(command_id)
      @mutex.synchronize do
        authorize(actor, progress)
        Fuel.check(epoch == @epoch, "session_lost")
        fingerprint = Digest::SHA256.hexdigest({revision, action}.to_json)
        receipt_key = {actor, command_id}
        if receipt = @receipts[receipt_key]?
          Fuel.check(receipt[0] == fingerprint, "conflict")
          return JSON.parse(receipt[1].to_json)
        end
        Fuel.check(!@backlog, "saving_backlog")
        Fuel.check(revision == @view_revisions[actor], "revision_conflict")
        Fuel.check(!@results.has_key?(actor), "session_ended")
        Fuel.check(!@rules.finished?(JSON.parse(@state.to_json)), "session_ended")
        events = SessionEvents.new(Time.utc.to_unix)
        publish_candidate(@rules.apply(@state.clone, actor, action, SessionPresence.new(@members, @connections), events), initiator: actor, facts: events.facts)
        @started = true
        freeze_results
        result = view(actor)
        @receipts[receipt_key] = {fingerprint, result}
        @receipts.shift if @receipts.size > @receipt_limit
        JSON.parse(result.to_json)
      end
    end

    def connect(actor : String, progress : JSON::Any? = nil) : String
      @mutex.synchronize do
        authorize(actor, progress)
        reset_input(actor)
        @sequences[actor] = -1_i64
        @connections[actor] = Fuel.id
      end
    end

    private def reset_input(actor)
      @latest_inputs.delete(actor)
      advance(actor) if (@sequences.delete(actor) || -1_i64) >= 0
    end

    def input(actor : String, generation : String, sequence : Int64, action : JSON::Any, progress : JSON::Any? = nil) : JSON::Any
      @mutex.synchronize do
        accept_input(actor, generation, sequence, action, progress)
        view(actor)
      end
    end

    # The socket writer delivers snapshots separately at its own cadence.
    def socket_input(actor : String, generation : String, sequence : Int64, action : JSON::Any, progress : JSON::Any? = nil) : Nil
      @mutex.synchronize { accept_input(actor, generation, sequence, action, progress) }
    end

    private def accept_input(actor, generation, sequence, action, progress)
      authorize(actor, progress, generation: generation)
      Fuel.check(!@backlog && @effect_error.nil?, "saving_backlog")
      Fuel.check(sequence >= 0 && sequence > @sequences[actor], "stale_input")
      Fuel.check(!@results.has_key?(actor), "session_ended")
      Fuel.check(!@rules.finished?(@state.clone), "session_ended")
      deferred = @rules.as?(RealtimeRules).try(&.latest_input?(actor, action.clone))
      if deferred
        @latest_inputs[actor] = action.clone
        advance(actor)
      else
        events = SessionEvents.new(Time.utc.to_unix)
        publish_candidate(@rules.apply(@state.clone, actor, action, SessionPresence.new(@members, @connections), events), initiator: actor, facts: events.facts)
      end
      @started = true
      @sequences[actor] = sequence
      freeze_results unless deferred
    end

    def tick(dt : Time::Span)
      @mutex.synchronize do
        return if @ended || !@started || @backlog
        presence = SessionPresence.new(@members, @connections)
        return unless @rules.tick?(@state.clone, presence)
        events = SessionEvents.new(Time.utc.to_unix)
        candidate = if rules = @rules.as?(RealtimeRules)
                      @latest_inputs.clear if !@latest_inputs.empty? && rules.finished?(@state.clone)
                      rules.tick_with_inputs(@state.clone, dt, presence, @latest_inputs.clone, events)
                    else
                      @rules.tick(@state.clone, dt, presence, events)
                    end
        publish_candidate(candidate, facts: events.facts)
        @latest_inputs.clear
        freeze_results
      end
    rescue error : Error
      raise error unless error.code == "saving_backlog"
    end

    def pending_effects : Int32
      @mutex.synchronize { @pending.size }
    end

    def pending_work : Int32
      @mutex.synchronize { @pending.size + @results.keys.count { |actor| !@settled.includes?(actor) } }
    end

    def begin_effect : Effect?
      @mutex.synchronize do
        return nil if @effect_inflight || @effect_error || @pending.empty? || @effect_retry_at.try { |at| Time.instant < at }
        @effect_inflight = true
        @pending.first
      end
    end

    def retry_effect(effect : Effect, error : String? = nil, delay = Time::Span.zero)
      @mutex.synchronize do
        if @pending.first?.try(&.id) == effect.id
          @effect_inflight = false
          @view_revisions.each_key { |actor| advance(actor) } if @effect_error != error
          @effect_error = error
          @effect_retry_at = Time.instant + delay
        end
      end
    end

    def finish_effect(effect : Effect, receipts : Hash(String, JSON::Any))
      @mutex.synchronize do
        return unless @pending.first?.try(&.id) == effect.id && @effect_inflight
        reply = receipts[effect.actor]? || raise Error.new("missing_receipt")
        backlog_before = @backlog
        candidate = @rules.acknowledge(JSON.parse(@state.to_json), effect, reply)
        publish_candidate(candidate, effect.id)
        @effect_inflight = false
        @effect_retry_at = nil
        receipts.each do |actor, receipt|
          next unless @members.includes?(actor)
          sequence = (@receipt_sequences[actor]? || 0_i64) + 1_i64
          @receipt_sequences[actor] = sequence
          log = @receipt_log[actor] ||= [] of JSON::Any
          log << Fuel.json({sequence: sequence.to_s, operation: receipt})
          while log.size > @event_limit || log.to_json.bytesize > 16384
            log.shift
          end
          advance(actor)
        end
        # Saving pressure is visible to everyone; receipts only to their recipients.
        @view_revisions.each_key { |actor| advance(actor) } if backlog_before != @backlog
      end
    end

    def pending_result? : Bool
      @mutex.synchronize { !@pending.empty? || @results.keys.any? { |actor| !@settled.includes?(actor) } }
    end

    def unsettled_result?(participants : Array(String)) : Bool
      @mutex.synchronize do
        !@results.empty? && participants.any? { |actor| @results.has_key?(actor) && !@settled.includes?(actor) }
      end
    end

    def pending_for?(actor : String) : Bool
      @mutex.synchronize { @pending.any? { |effect| effect.actor == actor } || @results.has_key?(actor) && !@settled.includes?(actor) }
    end

    def quarantined? : Bool
      @mutex.synchronize { !@effect_error.nil? || !@result_errors.empty? }
    end

    def finished? : Bool
      @mutex.synchronize { @ended || @rules.finished?(JSON.parse(@state.to_json)) || !@members.empty? && @members.all? { |a| @results.has_key?(a) } }
    end

    def disposable? : Bool
      @mutex.synchronize { @ended && @pending.empty? && !@effect_inflight && @results.keys.none? { |a| !@settled.includes?(a) } }
    end

    @settling = false
    @result_errors = {} of String => String
    @result_retry_at : Time::Instant?

    private def result_ready?(actor)
      !@settled.includes?(actor) && !@result_errors.has_key?(actor)
    end

    def begin_results : Bool
      @mutex.synchronize do
        return false if @settling || @results.empty? || !@pending.empty? || @result_retry_at.try { |at| Time.instant < at }
        @settling = @results.any? { |actor, _| result_ready?(actor) }
      end
    end

    def settle_results(store : Store, analytics : Questmetry?)
      batch = @mutex.synchronize do
        @results.compact_map do |actor, result|
          {actor, result, @result_revisions[actor]?, @streams[actor]?} if result_ready?(actor)
        end
      end
      batch.each do |actor, result, revision, stream|
        inserted = store.settle_result(actor, @id, result)
        finish_result(actor, result, inserted, revision, store, analytics)
      rescue error
        if error.is_a?(Error) && error.code == "account_missing"
          @mutex.synchronize { @settled.add(actor) if @results[actor]? == result }
        elsif error.is_a?(Error) && error.code.in?("invalid_result", "invalid_key", "conflict")
          @mutex.synchronize do
            # One frozen result per admission. Invalid values such as NaN cannot be compared.
            if @streams[actor]? == stream && @results.has_key?(actor) && result_ready?(actor)
              @result_errors[actor] = error.code
              advance(actor)
            end
          end
        else
          @mutex.synchronize { @result_retry_at = Time.instant + 1.second }
          STDERR.puts "Fuel room result postponed"
        end
      end
    ensure
      @mutex.synchronize { @settling = false }
    end

    def persist_result(store : Store, credential : Credential, analytics : Questmetry? = nil)
      return if @mutex.synchronize { @results.empty? }
      actor = store.authenticate(credential)
      result, revision = @mutex.synchronize do
        authorize(actor, refresh_activity: false)
        {result_ready?(actor) ? @results[actor]? : nil, @result_revisions[actor]?}
      end
      return unless result
      newly_committed = false
      store.record_result(credential, @id, result.board, result.score, result.name, result.progress, result.outcome) do |_, _|
        newly_committed = true
      end
      finish_result(actor, result, newly_committed, revision, store, analytics)
    end

    private def finish_result(actor, result, newly_committed, revision, store, analytics)
      @mutex.synchronize { @settled.add(actor) if @results[actor]? == result }
      if newly_committed && revision
        analytics.try(&.emit(actor, store.digest("analytics-result-id", {@id, actor}.to_json), "session_finished", @id, JSON.parse("{}"), revision: revision))
      end
    end

    def drain_events(limit = 25) : Array(SessionEvent)
      @mutex.synchronize { @events.shift(Math.min(Math.max(limit, 0), @events.size)) }
    end

    private def freeze_results
      @members.each do |actor|
        next if @results.has_key?(actor)
        if result = @rules.result(@state.clone, actor)
          @latest_inputs.delete(actor)
          @results[actor] = result
          if revision = @analytics_revisions[actor]?
            @result_revisions[actor] = revision
          end
        end
      end
    end

    private def authorize(actor : String, progress : JSON::Any? = nil, refresh_activity : Bool = true, generation : String? = nil)
      Fuel.check(!@ended, "session_ended")
      Fuel.check(@members.includes?(actor), "forbidden")
      Fuel.check(generation.nil? || @connections[actor]? == generation, "stale_connection")
      @rules.authorize(@state.clone, actor, progress || JSON.parse("{}"))
      @activity[actor] = Time.instant if refresh_activity
    end

    # Only the JSON produced by Rules#project(...).to_json enters this cache.
    private record EncodedProjection, raw : String do
      def to_json(builder : JSON::Builder)
        builder.raw(raw)
      end
    end

    private def view(actor : String) : JSON::Any
      Fuel.json(view_fields(actor))
    end

    private def view_fields(actor : String)
      visible = @visible[actor] ||= @rules.project(@state.clone, actor).to_json
      log = @receipt_log[actor]? || [] of JSON::Any
      cursor = @receipt_sequences[actor]? || 0_i64
      {session_id: @id, mode: @mode, code: @code, epoch: @epoch, revision: @view_revisions[actor].to_s, server_time: Time.utc.to_rfc3339,
       state: EncodedProjection.new(visible), ready: @ready.size == @members.size,
       last_input: (@sequences[actor]? || -1_i64).to_s, saving_backlog: @backlog, effect_error: @effect_error || @result_errors[actor]?,
       receipt_cursor: cursor.to_s, receipt_base: (log.first?.try(&.["sequence"].as_s) || (cursor + 1).to_s), receipts: log}
    end

    private def effect_fingerprint(effect : Effect) : String
      Digest::SHA256.hexdigest({effect.actor, effect.action, Fuel.canonical(effect.payload)}.to_json)
    end

    private def publish_candidate(candidate : JSON::Any, remove : String? = nil, excluding : String? = nil, preferences = {} of String => Int64, facts = [] of SessionEvent, additions = [] of String, initiator : String? = nil, force = false)
      Fuel.check(@effect_error.nil?, "saving_backlog")
      retained = @pending.reject { |effect| effect.id == remove }
      seen = Set(String).new
      @rules.effects(JSON.parse(candidate.to_json), Time.utc.to_unix).each do |descriptor|
        id = "#{@epoch}-#{descriptor.id}"
        Fuel.check(id != remove, "effect_acknowledgement")
        Fuel.check(seen.add?(id), "effect_conflict")
        if prior = retained.find { |effect| effect.id == id }
          Fuel.check(effect_fingerprint(prior) == effect_fingerprint(descriptor), "effect_conflict")
        else
          revisions = @analytics_revisions.merge(preferences)
          frozen = descriptor.preferences.empty? ? revisions : descriptor.preferences
          retained << Effect.new(id, descriptor.actor, descriptor.action, descriptor.payload, descriptor.occurred_at, @id, @epoch, frozen)
        end
      end
      if retained.size > @effect_limit
        unless @backlog
          @backlog = true
          @view_revisions.each_key { |actor| advance(actor) }
        end
        raise Error.new("saving_backlog")
      end
      views = project_views(candidate, additions, excluding)
      @state = candidate
      @pending = retained
      @analytics_revisions.merge!(preferences)
      facts.each do |fact|
        next if @milestones.includes?(fact.id) || @milestones.size >= 16384
        @milestones.add(fact.id)
        next if @events.size >= 256
        @events << SessionEvent.new("#{@epoch}-#{fact.id}", fact.actor, fact.name, fact.properties,
          fact.occurred_at, @analytics_revisions[fact.actor]?)
      end
      @backlog = false
      changed(views, initiator, force || !additions.empty?)
    end

    private def remember(actor : String)
      @streams[actor] = Fuel.id
      @activity[actor] = Time.instant
      @view_revisions[actor] = @view_revisions.has_key?(actor) ? @view_revisions[actor] + 1 : @admission_floor
      @receipt_sequences[actor] = @admission_floor if @admission_floor > 0
    end

    private def project_views(state, additions = [] of String, excluding : String? = nil)
      views = {} of String => String
      (@members + additions).each do |actor|
        next if actor == excluding
        views[actor] = @rules.project(state.clone, actor).to_json
      end
      views
    end

    private def changed(views, initiator : String? = nil, force = false)
      @members.each do |actor|
        next unless visible = views[actor]?
        next unless @view_revisions.has_key?(actor)
        advance(actor) if force || actor == initiator || @visible[actor]? != visible
      end
      @visible = views
    end
  end

  class Sessions
    record MatchOutcome, reply : JSON::Any, party : Array(String), capacity : Int32, created_at : Time::Instant
    @rooms = {} of String => Room
    @tickets = {} of Tuple(String, String) => JSON::Any
    @parties = {} of Tuple(String, String) => Array(String)
    @ticket_created = {} of Tuple(String, String) => Time::Instant
    @ticket_capacity = {} of Tuple(String, String) => Int32
    @ticket_generation = {} of Tuple(String, String) => String
    @cancelled = {} of Tuple(String, String, String) => Time::Instant
    @matched = {} of Tuple(String, String, String) => MatchOutcome
    @playing = {} of String => String
    @retired_events = [] of Tuple(String, SessionEvent)
    @mutex = Mutex.new

    def initialize(@rules : Rules, @max_rooms = 1000, @max_tickets = 2000, @ttl : Time::Span? = 6.hours, @ticket_ttl = 5.minutes, @modes = {} of String => ModePolicy, @idle_timeout = 30.seconds, @invite_ttl : Time::Span? = 5.minutes)
      Fuel.check(@idle_timeout > Time::Span.zero, "invalid_limit")
      @modes.each do |mode, policy|
        Fuel.key(mode)
        Fuel.check(Room.valid_capacity?(policy.capacity, policy.shared), "invalid_capacity")
      end
    end

    def create(actor : String, mode : String, capacity = 2, public = false, late_join = true, progress : JSON::Any = JSON.parse("{}"), preferences = {} of String => Int64) : Room
      @mutex.synchronize { create_unlocked(actor, mode, capacity, public, late_join, progress, preferences) }
    end

    def get(id : String) : Room
      @mutex.synchronize { @rooms[id]? || raise Error.new("session_lost") }
    end

    def join(actor : String, id : String, progress : JSON::Any = JSON.parse("{}"), preferences = {} of String => Int64) : Room
      @mutex.synchronize do
        room = @rooms[id]? || raise Error.new("session_lost")
        join_unlocked(actor, room, progress, preferences)
      end
    end

    def join_code(actor : String, value : String, progress : JSON::Any = JSON.parse("{}"), preferences = {} of String => Int64) : Room
      code = Invite.normalize(value)
      @mutex.synchronize do
        ttl = @invite_ttl
        room = @rooms.values.find { |r| r.code == code && (ttl.nil? || Time.instant - r.created_at < ttl) }
        raise Error.new("invalid_code") unless room
        join_unlocked(actor, room, progress, preferences)
      end
    end

    def list(mode : String) : Array(JSON::Any)
      @mutex.synchronize { @rooms.values.select { |r| r.mode == mode }.compact_map(&.listing).first(100) }
    end

    # Recover an unknown admission outcome without creating a second room.
    def mine(actor : String) : Array(JSON::Any)
      @mutex.synchronize do
        @rooms.values.select(&.member?(actor)).map do |room|
          Fuel.json({session_id: room.id, epoch: room.epoch, mode: room.mode, code: room.code})
        end
      end
    end

    def snapshot(actor : String, id : String, progress : JSON::Any? = nil) : JSON::Any
      get(id).snapshot(actor, progress: progress)
    end

    def command(actor : String, id : String, epoch : String, command_id : String, revision : Int64, action : JSON::Any) : JSON::Any
      get(id).command(actor, epoch, command_id, revision, action)
    end

    def match_candidates(mode : String) : Array(String)
      @mutex.synchronize { @tickets.keys.select { |key| key[1] == mode }.first(31).map(&.[0]) }
    end

    def match(actor : String, mode : String, generation = "default", profiles = {} of String => JSON::Any, preferences = {} of String => Int64) : JSON::Any
      match_party([actor], mode, @modes[mode]?.try(&.capacity) || 2, generation, profiles, preferences)
    end

    # Game code must verify party consent before calling this trusted API.
    def match_party(actors : Array(String), mode : String, capacity : Int32, generation = "default", profiles = {} of String => JSON::Any, preferences = {} of String => Int64) : JSON::Any
      Fuel.key(mode)
      Fuel.key(generation)
      Fuel.check(@modes.empty? || @modes.has_key?(mode), "invalid_mode")
      if policy = @modes[mode]?
        Fuel.check(!policy.shared && capacity == policy.capacity, "invalid_mode")
        Fuel.check(actors.all? { |actor| profiles.has_key?(actor) }, "missing_profile")
      end
      Fuel.check(!actors.empty? && actors.uniq == actors && (2..32).includes?(capacity) && actors.size <= capacity, "invalid_party")
      @mutex.synchronize do
        key = {actors.first, mode}
        if outcome = @matched[{actors.first, mode, generation}]?
          Fuel.check(outcome.party == actors && outcome.capacity == capacity, "conflict")
          return outcome.reply
        end
        if prior = @tickets[key]?
          Fuel.check(@parties[key] == actors && @ticket_capacity[key] == capacity && @ticket_generation[key] == generation, "conflict")
          return prior
        end
        Fuel.check(actors.none? { |actor| @cancelled.has_key?({actor, mode, generation}) }, "match_cancelled")
        actors.each do |actor|
          if playing = @playing[actor]?
            room = @rooms[playing]?
            Fuel.check(room.nil? || room.finished? || !room.member?(actor), "conflict")
            @playing.delete(actor)
          end
        end
        actors.each { |actor| check_admission(actor) }
        Fuel.check(@tickets.keys.none? { |k| actors.includes?(k[0]) }, "conflict")
        Fuel.check(@tickets.size + actors.size <= @max_tickets, "capacity")
        # Keep parties intact, but skip an earlier party when another combination
        # can fill the room. Capacity bounds this subset search to 33 states.
        needed = capacity - actors.size
        combinations = {0 => [] of Array(String)}
        @tickets.each_key do |k|
          party = @parties[k]
          if k[1] == mode && k[0] == party.first && @ticket_capacity[k] == capacity && party.all? { |member| can_admit?(member) && (@modes.empty? || profiles.has_key?(member)) }
            combinations.keys.sort.reverse_each do |size|
              total = size + party.size
              if total <= needed && !combinations.has_key?(total)
                combinations[total] = combinations[size] + [party]
              end
            end
          end
          break if combinations.has_key?(needed)
        end
        members = actors + (combinations[needed]? || [] of Array(String)).flatten
        if members.size == capacity
          Fuel.check(@matched.size + members.size <= @max_tickets, "capacity")
          members.each { |actor| check_admission(actor) }
          room = create_unlocked(members.first, mode, capacity, false, false, profiles[members.first]? || JSON.parse("{}"), preferences)
          begin
            members.each { |actor| check_exclusive(actor, mode, room.id) }
            room.join(members, profiles, preferences)
          rescue error
            remove_room_unlocked(room.id, retain_events: false)
            raise error
          end
          result = Fuel.json({status: "matched", session_id: room.id})
          members.each do |a|
            k = {a, mode}
            member_generation = @ticket_generation[k]? || generation
            party = @parties[k]? || actors
            @matched[{a, mode, member_generation}] = MatchOutcome.new(result, party.dup, capacity, Time.instant)
            @playing[a] = room.id
            forget_ticket(k)
          end
          return result
        end
        actors.each do |a|
          k = {a, mode}
          @tickets[k] = Fuel.json({status: "waiting"})
          @parties[k] = actors.dup
          @ticket_capacity[k] = capacity
          @ticket_created[k] = Time.instant
          @ticket_generation[k] = generation
        end
        @tickets[key]
      end
    end

    def cancel_match(actor : String, mode : String, generation = "default") : JSON::Any
      Fuel.key(mode)
      Fuel.key(generation)
      @mutex.synchronize do
        key = {actor, mode}
        if outcome = @matched[{actor, mode, generation}]?
          return outcome.reply
        end
        cancel_key = {actor, mode, generation}
        Fuel.check(@cancelled.has_key?(cancel_key) || @cancelled.size < @max_tickets, "capacity")
        @cancelled[cancel_key] = Time.instant
        return Fuel.json({status: "cancelled"}) if @ticket_generation[key]? != generation
        (@parties[key]? || [actor]).each do |a|
          @cancelled[{a, mode, generation}] = Time.instant
          forget_ticket({a, mode})
        end
        Fuel.json({status: "cancelled"})
      end
    end

    def remove_account(actor : String)
      @mutex.synchronize do
        @tickets.keys.select { |k| k[0] == actor }.each { |k| cancel_party(k) }
        @playing.delete(actor)
        @matched.reject! { |k, _| k[0] == actor }
        @rooms.each_value { |r| r.leave(actor, force: true) }
      end
    end

    def cleanup
      rooms.each { |room| room.expire_idle(@idle_timeout) }
      @mutex.synchronize do
        @cancelled.reject! { |_, created| Time.instant - created >= @ticket_ttl }
        @matched.reject! { |_, outcome| Time.instant - outcome.created_at >= @ticket_ttl }
        ttl = @ttl
        expired = @rooms.select { |_, r| r.disposable? || !ttl.nil? && Time.instant - r.created_at >= ttl && !r.pending_result? }.keys
        expired.each { |id| remove_room_unlocked(id) }
        @tickets.keys.each do |key|
          next unless @tickets.has_key?(key)
          if Time.instant - @ticket_created[key] >= @ticket_ttl
            cancel_party(key)
          end
        end
        @playing.reject! { |actor, id| !@rooms.has_key?(id) || !@rooms[id].member?(actor) }
      end
    end

    private def forget_ticket(key)
      @tickets.delete(key)
      @parties.delete(key)
      @ticket_created.delete(key)
      @ticket_capacity.delete(key)
      @ticket_generation.delete(key)
    end

    private def cancel_party(key)
      (@parties[key]? || [key[0]]).dup.each do |actor|
        k = {actor, key[1]}
        if generation = @ticket_generation[k]?
          @cancelled[{actor, key[1], generation}] = Time.instant
        end
        forget_ticket(k)
      end
    end

    def tick(dt : Time::Span)
      @mutex.synchronize { @rooms.values.dup }.each { |room| room.tick(dt) }
    end

    def rooms : Array(Room)
      @mutex.synchronize { @rooms.values.dup }
    end

    def preference(actor : String, revision : Int64)
      rooms.each { |room| room.preference(actor, revision) }
    end

    def drain_events(limit = 25) : Array(Tuple(String, SessionEvent))
      @mutex.synchronize { @retired_events.shift(Math.min(Math.max(limit, 0), @retired_events.size)) }
    end

    def active?(room : Room) : Bool
      !@modes[room.mode]?.try(&.shared) && !room.finished? && !room.members.empty?
    end

    def stats
      snapshot = rooms
      {rooms: snapshot.size, active: snapshot.count { |room| active?(room) },
       pending: snapshot.sum(&.pending_work), quarantined: snapshot.count(&.quarantined?)}
    end

    private def create_unlocked(actor, mode, capacity, public, late_join, progress : JSON::Any = JSON.parse("{}"), preferences = {} of String => Int64) : Room
      Fuel.check(@modes.empty? || @modes.has_key?(mode), "invalid_mode")
      policy = @modes[mode]?
      if policy
        capacity, public, late_join = policy.capacity, policy.public, policy.late_join
        if policy.shared && (existing = @rooms.values.find { |room| room.mode == mode && !room.finished? })
          return join_unlocked(actor, existing, progress, preferences)
        end
      end
      @rooms.select { |_, room| room.disposable? }.keys.each { |id| remove_room_unlocked(id) }
      Fuel.check(@rooms.size < @max_rooms, "capacity")
      check_exclusive(actor, mode)
      check_admission(actor)
      8.times do
        room = Room.new(@rules, actor, mode, capacity, public, late_join: late_join, progress: progress, start_immediately: policy.try(&.start_immediately) || false, preferences: preferences, shared: policy.try(&.shared) || false)
        next if @rooms.values.any? { |r| r.code == room.code }
        @rooms[room.id] = room
        return room
      end
      raise Error.new("capacity")
    end

    private def check_admission(actor : String)
      Fuel.check(@rooms.values.none?(&.pending_for?(actor)), "pending_result")
      Fuel.check(can_admit?(actor), "capacity")
    end

    private def remove_room_unlocked(id : String, retain_events = true)
      if room = @rooms.delete(id)
        room.retire_streams
        if retain_events
          room.drain_events(256).each do |fact|
            break if @retired_events.size >= 256
            @retired_events << {room.id, fact}
          end
        end
      end
    end

    private def can_admit?(actor : String) : Bool
      @rooms.values.none?(&.pending_for?(actor)) && @rooms.values.count { |r| r.member?(actor) } < 8
    end

    private def check_exclusive(actor : String, mode : String, target : String? = nil)
      @rooms.each_value do |room|
        next if room.id == target || !room.member?(actor)
        Fuel.check(!(@modes[mode]?.try(&.exclusive) || @modes[room.mode]?.try(&.exclusive)), "already_joined")
      end
    end

    private def join_unlocked(actor : String, room : Room, progress : JSON::Any = JSON.parse("{}"), preferences = {} of String => Int64) : Room
      if room.member?(actor)
        room.preference(actor, preferences[actor]) if preferences.has_key?(actor)
        return room
      end
      Fuel.check(!room.finished?, "session_ended")
      # Report the target's capacity before an unrelated membership conflict.
      Fuel.check(room.members.size < room.capacity, "full")
      check_exclusive(actor, room.mode, room.id)
      check_admission(actor)
      room.join([actor], {actor => progress}, preferences)
      room
    end
  end

  class Ticker
    @accumulated = Time::Span.zero

    def initialize(@sessions : Sessions, @step = 50.milliseconds, @max_steps = 4)
      Fuel.check(@step > Time::Span.zero && @max_steps > 0, "invalid_tick")
    end

    def advance(elapsed : Time::Span) : Int32
      Fuel.check(elapsed >= Time::Span.zero, "invalid_tick")
      @accumulated = Math.min(@accumulated + elapsed, @step * @max_steps)
      count = 0
      while @accumulated >= @step
        @sessions.tick(@step)
        @accumulated -= @step
        count += 1
      end
      count
    end
  end
end
