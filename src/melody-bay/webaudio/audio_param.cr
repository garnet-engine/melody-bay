module MelodyBay
  # Timeline automation event kinds for `AudioParam`.
  struct AudioParamEvent
    enum Kind
      SetValue
      LinearRamp
      ExponentialRamp
      SetTarget
      ValueCurve
    end

    getter kind : Kind
    getter time : Float64
    getter value : Float32
    getter time_constant : Float64
    getter duration : Float64
    property active_until : Float64?
    getter curve_values : Array(Float32)?

    def initialize(
      @kind : Kind,
      @time : Float64,
      @value : Float32 = 0.0_f32,
      @time_constant : Float64 = 0.0,
      @duration : Float64 = 0.0,
      @active_until : Float64? = nil,
      @curve_values : Array(Float32)? = nil,
    )
    end

    def ramp? : Bool
      @kind.linear_ramp? || @kind.exponential_ramp?
    end
  end

  # Monotonic cursor cache for fast sequential `AudioParam` evaluation.
  class ParamTimelineRuntime
    property? initialized : Bool = false
    property last_time : Float64 = 0.0
    property next_event_index : Int32 = 0
    property previous_time : Float64 = 0.0
    property previous_value : Float32 = 0.0_f32
  end

  # WebAudio `AudioParam` with full timeline automation and audio-rate modulation.
  class AudioParam
    enum TimeDomain
      Local
      Global
    end

    getter default_value : Float32
    getter min_value : Float32
    getter max_value : Float32
    getter automation_rate : AutomationRate
    getter owner_node_id : Int32
    getter param_key : String
    property time_domain : TimeDomain
    @current_value : Float32
    @fixed_automation_rate : AutomationRate?
    @events : Array(AudioParamEvent)
    @context : AudioContext?

    def initialize(
      default_value : Float32,
      min_value : Float32 = -Float32::INFINITY,
      max_value : Float32 = Float32::INFINITY,
      @automation_rate : AutomationRate = AutomationRate::ARate,
      @fixed_automation_rate : AutomationRate? = nil,
      @owner_node_id : Int32 = -1,
      @param_key : String = "",
      @time_domain : TimeDomain = TimeDomain::Local,
      @context : AudioContext? = nil,
    )
      @min_value = Math.min(min_value, max_value)
      @max_value = Math.max(min_value, max_value)
      @default_value = clamp_value(default_value)
      @current_value = @default_value
      @events = [] of AudioParamEvent
    end

    def id : ParamId
      ParamId.new(@owner_node_id, @param_key)
    end

    protected def fixed_automation_rate=(rate : AutomationRate?) : AutomationRate?
      @fixed_automation_rate = rate
      @automation_rate = rate if rate
      rate
    end

    protected def bind_context(ctx : AudioContext?) : Nil
      @context = ctx
    end

    def automation_rate=(rate : AutomationRate) : AutomationRate
      if (fixed = @fixed_automation_rate) && fixed != rate
        raise GraphError.new(GraphError::Kind::InvalidAutomationRate)
      end
      @automation_rate = rate
    end

    # ameba:disable Naming/AccessorMethodName
    def set_automation_rate(rate : AutomationRate) : self
      self.automation_rate = rate
      self
    end

    def value : Float32
      value_at(current_context_time)
    end

    def value=(val : Float32) : Float32
      set_value(val)
      val
    end

    # ameba:disable Naming/AccessorMethodName
    def set_value(val : Float32) : self
      validate_value!(val)
      @current_value = clamp_value(val)
      now = current_context_time
      @events.reject! { |e| e.kind.set_value? && (e.time - now).abs <= Float64::EPSILON }
      push_event(AudioParamEvent.new(AudioParamEvent::Kind::SetValue, now, val))
      self
    end

    private def current_context_time : Float64
      @context.try(&.current_time) || 0.0
    end

    def set_value_at_time(val : Float32, start_time : Float64) : self
      validate_time!(start_time)
      validate_value!(val)
      validate_event_time_for_value_curves!(start_time)
      push_event(AudioParamEvent.new(AudioParamEvent::Kind::SetValue, Math.max(start_time, 0.0), val))
      self
    end

    def linear_ramp_to_value_at_time(val : Float32, end_time : Float64) : self
      validate_time!(end_time)
      validate_value!(val)
      validate_event_time_for_value_curves!(end_time)
      push_event(AudioParamEvent.new(AudioParamEvent::Kind::LinearRamp, Math.max(end_time, 0.0), val))
      self
    end

    def exponential_ramp_to_value_at_time(val : Float32, end_time : Float64) : self
      validate_time!(end_time)
      validate_value!(val)
      if val == 0.0_f32
        raise GraphError.new(GraphError::Kind::InvalidAutomationValue)
      end
      validate_event_time_for_value_curves!(end_time)
      push_event(AudioParamEvent.new(AudioParamEvent::Kind::ExponentialRamp, Math.max(end_time, 0.0), val))
      self
    end

    def set_target_at_time(target : Float32, start_time : Float64, time_constant : Float64) : self
      validate_time!(start_time)
      validate_value!(target)
      if !time_constant.finite? || time_constant < 0.0
        raise GraphError.new(GraphError::Kind::InvalidAutomationValue)
      end
      validate_event_time_for_value_curves!(start_time)
      push_event(AudioParamEvent.new(
        AudioParamEvent::Kind::SetTarget,
        Math.max(start_time, 0.0),
        target,
        time_constant: Math.max(time_constant, Float64::MIN_POSITIVE)
      ))
      self
    end

    def set_value_curve_at_time(
      values : Indexable(Float32),
      start_time : Float64,
      duration : Float64,
    ) : self
      validate_time!(start_time)
      if values.size < 2 || !duration.finite? || duration <= 0.0 || values.any? { |v| !v.finite? }
        raise GraphError.new(GraphError::Kind::InvalidAutomationValue)
      end
      validate_value_curve_interval!(start_time, duration)
      push_event(AudioParamEvent.new(
        AudioParamEvent::Kind::ValueCurve,
        Math.max(start_time, 0.0),
        duration: Math.max(duration, Float64::MIN_POSITIVE),
        curve_values: values.map(&.to_f32)
      ))
      self
    end

    def cancel_scheduled_values(cancel_time : Float64) : self
      validate_time!(cancel_time)
      t = Math.max(cancel_time, 0.0)
      @events.select! { |event| event_before_cancel_scheduled?(event, t) }
      self
    end

    def cancel_and_hold_at_time(cancel_time : Float64) : self
      validate_time!(cancel_time)
      t = Math.max(cancel_time, 0.0)
      held = value_at(t)
      replacement = replacement_event_for_hold(t, held)
      truncate_active_value_curves(t)
      @events.select! { |event| event_before_cancel_hold?(event, t) }
      @events << replacement
      sort_events!
      self
    end

    def value_at(time : Float64) : Float32
      prev_time = 0.0
      prev_value = @current_value

      @events.each_with_index do |event, index|
        result = step_event(event, index, time, prev_time, prev_value)
        return clamp_value(result[0]) if result[1]

        prev_time = result[2]
        prev_value = result[3]
      end

      clamp_value(prev_value)
    end

    def value_at_monotonic(time : Float64, runtime : ParamTimelineRuntime) : Float32
      return value_at(time) if @events.any?(&.kind.set_target?)

      if !runtime.initialized? || time < runtime.last_time
        runtime.initialized = true
        runtime.next_event_index = 0
        runtime.previous_time = 0.0
        runtime.previous_value = @current_value
      end
      runtime.last_time = time

      while runtime.next_event_index < @events.size
        event = @events[runtime.next_event_index]
        result = step_event(event, runtime.next_event_index, time, runtime.previous_time, runtime.previous_value)
        return clamp_value(result[0]) if result[1]

        runtime.previous_time = result[2]
        runtime.previous_value = result[3]
        runtime.next_event_index += 1
      end

      clamp_value(runtime.previous_value)
    end

    def clamp_value(val : Float32) : Float32
      val.clamp(@min_value, @max_value)
    end

    def clone_for_node(node_id : Int32) : AudioParam
      cloned = AudioParam.new(
        @default_value,
        min_value: @min_value,
        max_value: @max_value,
        automation_rate: @automation_rate,
        fixed_automation_rate: @fixed_automation_rate,
        owner_node_id: node_id,
        param_key: @param_key,
        time_domain: @time_domain
      )
      cloned.copy_state_from(@current_value, @events)
      cloned
    end

    protected def copy_state_from(current_value : Float32, events : Array(AudioParamEvent)) : Nil
      @current_value = current_value
      @events = events.map do |e|
        AudioParamEvent.new(
          e.kind,
          e.time,
          e.value,
          e.time_constant,
          e.duration,
          e.active_until,
          e.curve_values.try(&.dup)
        )
      end
    end

    def event_time_valid_for_curves?(time : Float64) : Bool
      !@events.any? do |event|
        event.kind.value_curve? && time > event.time && time < event.time + event.duration
      end
    end

    # Returns {return_value, should_return, next_prev_time, next_prev_value}
    private def step_event(
      event : AudioParamEvent,
      index : Int32,
      time : Float64,
      prev_time : Float64,
      prev_value : Float32,
    ) : Tuple(Float32, Bool, Float64, Float32)
      case event.kind
      when .set_value?
        return {prev_value, true, prev_time, prev_value} if time < event.time

        {0.0_f32, false, event.time, event.value}
      when .linear_ramp?
        if time <= event.time
          val = interpolate_linear(prev_time, prev_value, event.time, event.value, time)
          return {val, true, prev_time, prev_value}
        end
        {0.0_f32, false, event.time, event.value}
      when .exponential_ramp?
        if time <= event.time
          val = interpolate_exponential(prev_time, prev_value, event.time, event.value, time)
          return {val, true, prev_time, prev_value}
        end
        {0.0_f32, false, event.time, event.value}
      when .set_target?
        step_set_target(event, index, time, prev_time, prev_value)
      when .value_curve?
        step_value_curve(event, time, prev_time, prev_value)
      else
        {0.0_f32, false, prev_time, prev_value}
      end
    end

    private def step_set_target(
      event : AudioParamEvent,
      index : Int32,
      time : Float64,
      prev_time : Float64,
      prev_value : Float32,
    ) : Tuple(Float32, Bool, Float64, Float32)
      return {prev_value, true, prev_time, prev_value} if time < event.time
      return {event.value, true, prev_time, prev_value} if event.time_constant <= Float64::EPSILON

      if (next_event = @events[index + 1]?) && next_event.ramp?
        return {0.0_f32, false, event.time, prev_value}
      end

      decayed = event.value + (prev_value - event.value) * Math.exp(-(time - event.time) / event.time_constant).to_f32
      {0.0_f32, false, time, decayed}
    end

    private def step_value_curve(
      event : AudioParamEvent,
      time : Float64,
      prev_time : Float64,
      prev_value : Float32,
    ) : Tuple(Float32, Bool, Float64, Float32)
      return {prev_value, true, prev_time, prev_value} if time < event.time

      values = event.curve_values
      return {0.0_f32, false, prev_time, prev_value} if values.nil? || values.empty?

      active_end = event.active_until || (event.time + event.duration)
      if time < active_end
        return {sample_value_curve(values, event.time, event.duration, time), true, prev_time, prev_value}
      end

      end_val = sample_value_curve(values, event.time, event.duration, active_end)
      {0.0_f32, false, active_end, end_val}
    end

    private def interpolate_linear(
      t0 : Float64,
      v0 : Float32,
      t1 : Float64,
      v1 : Float32,
      time : Float64,
    ) : Float32
      span = t1 - t0
      return v1 if span <= Float64::EPSILON

      amount = ((time - t0) / span).clamp(0.0, 1.0).to_f32
      v0 + (v1 - v0) * amount
    end

    private def interpolate_exponential(
      t0 : Float64,
      v0 : Float32,
      t1 : Float64,
      v1 : Float32,
      time : Float64,
    ) : Float32
      span = t1 - t0
      return v1 if span <= Float64::EPSILON

      if v0 == 0.0_f32 || same_sign?(v0, v1) == false
        return time < t1 ? v0 : v1
      end

      amount = ((time - t0) / span).clamp(0.0, 1.0).to_f32
      v0 * ((v1 / v0) ** amount)
    end

    private def same_sign?(a : Float32, b : Float32) : Bool
      (a > 0.0_f32 && b > 0.0_f32) || (a < 0.0_f32 && b < 0.0_f32)
    end

    private def sample_value_curve(
      values : Array(Float32),
      start_time : Float64,
      duration : Float64,
      time : Float64,
    ) : Float32
      pos = ((time - start_time) / duration).clamp(0.0, 1.0)
      idx = pos * (values.size - 1).to_f64
      left = idx.floor.to_i
      right = idx.ceil.to_i
      return values[left] if left == right

      amount = (idx - left.to_f64).to_f32
      values[left] + (values[right] - values[left]) * amount
    end

    private def push_event(event : AudioParamEvent) : Nil
      @events << event
      sort_events!
    end

    private def sort_events! : Nil
      @events.sort_by!(&.time)
    end

    private def validate_time!(time : Float64) : Nil
      raise GraphError.new(GraphError::Kind::NegativeTime) if time < 0.0
      raise GraphError.new(GraphError::Kind::InvalidAutomationValue) unless time.finite?
    end

    private def validate_value!(val : Float32) : Nil
      raise GraphError.new(GraphError::Kind::InvalidAutomationValue) unless val.finite?
    end

    private def validate_event_time_for_value_curves!(time : Float64) : Nil
      unless event_time_valid_for_curves?(time)
        raise GraphError.new(GraphError::Kind::InvalidAutomationValue)
      end
    end

    private def validate_value_curve_interval!(start_time : Float64, duration : Float64) : Nil
      end_time = start_time + duration
      overlaps = @events.any? do |event|
        if event.kind.value_curve?
          next false if (event.time - start_time).abs <= Float64::EPSILON

          existing_end = event.active_until || (event.time + event.duration)
          start_time < existing_end && event.time < end_time
        else
          event.time > start_time && event.time < end_time
        end
      end
      raise GraphError.new(GraphError::Kind::InvalidAutomationValue) if overlaps
    end

    private def event_before_cancel_scheduled?(event : AudioParamEvent, cancel_time : Float64) : Bool
      if event.kind.value_curve?
        (event.active_until || (event.time + event.duration)) <= cancel_time
      else
        event.time < cancel_time
      end
    end

    private def event_before_cancel_hold?(event : AudioParamEvent, cancel_time : Float64) : Bool
      if event.kind.value_curve?
        (event.active_until || (event.time + event.duration)) <= cancel_time
      else
        event.time < cancel_time
      end
    end

    private def replacement_event_for_hold(cancel_time : Float64, held : Float32) : AudioParamEvent
      prev_time = 0.0
      @events.each do |event|
        if ramp_event = active_ramp_hold(event, prev_time, cancel_time, held)
          return ramp_event
        end
        next_prev, should_break = advance_hold_cursor(event, cancel_time)
        break if should_break

        prev_time = next_prev
      end
      AudioParamEvent.new(AudioParamEvent::Kind::SetValue, cancel_time, held)
    end

    private def active_ramp_hold(
      event : AudioParamEvent,
      prev_time : Float64,
      cancel_time : Float64,
      held : Float32,
    ) : AudioParamEvent?
      return unless event.ramp? && cancel_time <= event.time && cancel_time >= prev_time

      AudioParamEvent.new(event.kind, cancel_time, held)
    end

    private def advance_hold_cursor(event : AudioParamEvent, cancel_time : Float64) : Tuple(Float64, Bool)
      case event.kind
      when .set_value?, .set_target?
        {event.time, cancel_time < event.time}
      when .value_curve?
        active_end = event.active_until || (event.time + event.duration)
        {active_end, cancel_time >= event.time && cancel_time <= active_end}
      else
        {event.time, false}
      end
    end

    private def truncate_active_value_curves(cancel_time : Float64) : Nil
      @events.each_with_index do |event, i|
        next unless event.kind.value_curve?

        event_end = event.time + event.duration
        if cancel_time >= event.time && cancel_time <= event_end
          updated = event
          updated.active_until = cancel_time
          @events[i] = updated
        end
      end
    end
  end
end
