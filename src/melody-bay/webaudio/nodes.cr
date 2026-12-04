module MelodyBay
  # Base class for all nodes in a WebAudio `AudioContext` graph.
  abstract class AudioNode
    getter node_id : Int32
    getter context : AudioContext
    property label : String?
    property channel_config : ChannelConfig

    def initialize(
      @node_id : Int32,
      @context : AudioContext,
      @channel_config : ChannelConfig = ChannelConfig.new,
    )
    end

    abstract def number_of_inputs : Int32
    abstract def number_of_outputs : Int32
    abstract def clone_for_context(ctx : AudioContext) : AudioNode

    def channel_count : Int32
      @channel_config.channel_count
    end

    def channel_count=(count : Int32) : Int32
      set_channel_config(count, @channel_config.channel_count_mode, @channel_config.channel_interpretation)
      count
    end

    def channel_count_mode : ChannelCountMode
      @channel_config.channel_count_mode
    end

    def channel_count_mode=(mode : ChannelCountMode) : ChannelCountMode
      set_channel_config(@channel_config.channel_count, mode, @channel_config.channel_interpretation)
      mode
    end

    def channel_interpretation : ChannelInterpretation
      @channel_config.channel_interpretation
    end

    def channel_interpretation=(interpretation : ChannelInterpretation) : ChannelInterpretation
      set_channel_config(@channel_config.channel_count, @channel_config.channel_count_mode, interpretation)
      interpretation
    end

    def set_channel_config(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode = @channel_config.channel_count_mode,
      channel_interpretation : ChannelInterpretation = @channel_config.channel_interpretation,
    ) : self
      unless (1..32).includes?(channel_count)
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
      validate_channel_config!(channel_count, channel_count_mode, channel_interpretation)
      @channel_config = ChannelConfig.new(channel_count, channel_count_mode, channel_interpretation)
      self
    end

    def info : AudioNodeInfo
      AudioNodeInfo.new(
        number_of_inputs,
        number_of_outputs,
        channel_count,
        channel_count_mode,
        channel_interpretation
      )
    end

    def param(name : String) : AudioParam?
      nil
    end

    def parameter(name : String) : AudioParam?
      param(name)
    end

    def param_by_key(key : String) : AudioParam?
      param(key)
    end

    def connect(destination : AudioNode, output : Int32 = 0, input : Int32 = 0) : AudioNode
      @context.connect(self, destination, output: output, input: input)
      destination
    end

    def connect(destination : AudioParam, output : Int32 = 0) : Nil
      @context.connect(self, destination, output: output)
    end

    # Disconnects all outgoing audio and param connections from this node.
    def disconnect : Nil
      @context.disconnect_outputs(self)
      @context.disconnect_param_outputs(self)
    end

    # Disconnects all outgoing connections from the given output index.
    def disconnect(output : Int32) : Nil
      @context.disconnect_output_index(self, output)
    end

    # Disconnects all connections from this node to `destination`.
    def disconnect(destination : AudioNode) : Nil
      @context.disconnect_all_to(self, destination)
    end

    # Disconnects connections from `output` on this node to any input on `destination`.
    def disconnect(destination : AudioNode, output : Int32) : Nil
      @context.disconnect_output_to(self, destination, output)
    end

    # Disconnects a specific `(output, input)` connection to `destination`.
    def disconnect(destination : AudioNode, output : Int32, input : Int32) : Nil
      @context.disconnect(self, destination, output: output, input: input)
    end

    # Disconnects all connections from this node to `destination` AudioParam.
    def disconnect(destination : AudioParam) : Nil
      @context.disconnect_all_to_param(self, destination)
    end

    # Disconnects a specific `output` connection to `destination` AudioParam.
    def disconnect(destination : AudioParam, output : Int32) : Nil
      @context.disconnect(self, destination, output: output)
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      _ = channel_count
      _ = channel_count_mode
      _ = channel_interpretation
    end

    protected def validate_source_time!(time : Float64) : Nil
      raise GraphError.new(GraphError::Kind::NegativeTime) if time < 0.0
      raise GraphError.new(GraphError::Kind::InvalidAutomationValue) unless time.finite?
    end
  end

  # Terminal output node of an `AudioContext`.
  class AudioDestinationNode < AudioNode
    getter max_channel_count : Int32

    def initialize(
      node_id : Int32,
      context : AudioContext,
      channels : Int32 = 2,
      max_channel_count : Int32? = nil,
    )
      ch = channels.clamp(1, 32)
      @max_channel_count = (max_channel_count || Math.max(ch, 2)).clamp(ch, 32)
      super(
        node_id,
        context,
        ChannelConfig.new(ch, ChannelCountMode::Explicit, ChannelInterpretation::Speakers)
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      0
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      node = AudioDestinationNode.new(@node_id, ctx, @channel_config.channel_count, @max_channel_count)
      node.label = @label
      node
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      if !(1..@max_channel_count).includes?(channel_count) ||
         !channel_count_mode.explicit?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
      _ = channel_interpretation
    end
  end

  # Shared base class for scheduled source nodes (`OscillatorNode`,
  # `AudioBufferSourceNode`, `ConstantSourceNode`, `SoundDataSourceNode`)
  # matching W3C WebAudio `AudioScheduledSourceNode`.
  abstract class AudioScheduledSourceNode < AudioNode
    getter start_time : Float64 = 0.0
    getter stop_time : Float64? = nil
    getter? start_scheduled : Bool = false
    getter? stop_scheduled : Bool = false
    getter? ended : Bool = false
    @on_ended : (-> Nil)? = nil

    def on_ended(&block : -> Nil) : self
      @on_ended = block
      self
    end

    def ended=(value : Bool) : Bool
      was_ended = @ended
      @ended = value
      if value && !was_ended
        @on_ended.try(&.call)
      end
      value
    end

    def start(when_time : Float64 = 0.0) : self
      validate_source_time!(when_time)
      raise GraphError.new(GraphError::Kind::SourceAlreadyStarted) if @start_scheduled

      @start_time = Math.max(when_time, 0.0)
      @start_scheduled = true
      @ended = false
      self
    end

    def stop(when_time : Float64 = 0.0) : self
      validate_source_time!(when_time)
      raise GraphError.new(GraphError::Kind::SourceNotStarted) unless @start_scheduled
      return self if @ended

      @stop_time = Math.max(when_time, 0.0)
      @stop_scheduled = true
      self
    end
  end

  # 3D audio listener owned by an `AudioContext`.
  class AudioListener
    getter position_x : AudioParam
    getter position_y : AudioParam
    getter position_z : AudioParam
    getter forward_x : AudioParam
    getter forward_y : AudioParam
    getter forward_z : AudioParam
    getter up_x : AudioParam
    getter up_y : AudioParam
    getter up_z : AudioParam
    getter velocity_x : AudioParam
    getter velocity_y : AudioParam
    getter velocity_z : AudioParam

    def initialize(context : AudioContext? = nil)
      nid = ParamId::LISTENER_NODE_ID
      @position_x = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "positionX", context: context)
      @position_y = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "positionY", context: context)
      @position_z = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "positionZ", context: context)
      @forward_x = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "forwardX", context: context)
      @forward_y = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "forwardY", context: context)
      @forward_z = AudioParam.new(-1.0_f32, owner_node_id: nid, param_key: "forwardZ", context: context)
      @up_x = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "upX", context: context)
      @up_y = AudioParam.new(1.0_f32, owner_node_id: nid, param_key: "upY", context: context)
      @up_z = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "upZ", context: context)
      @velocity_x = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "velocityX", context: context)
      @velocity_y = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "velocityY", context: context)
      @velocity_z = AudioParam.new(0.0_f32, owner_node_id: nid, param_key: "velocityZ", context: context)
    end

    protected def bind_context(context : AudioContext?) : Nil
      [
        @position_x, @position_y, @position_z,
        @forward_x, @forward_y, @forward_z,
        @up_x, @up_y, @up_z,
        @velocity_x, @velocity_y, @velocity_z,
      ].each(&.bind_context(context))
    end

    def set_position(x : Float32, y : Float32, z : Float32) : self
      @position_x.set_value(x)
      @position_y.set_value(y)
      @position_z.set_value(z)
      self
    end

    def set_orientation(
      fx : Float32,
      fy : Float32,
      fz : Float32,
      ux : Float32,
      uy : Float32,
      uz : Float32,
    ) : self
      @forward_x.set_value(fx)
      @forward_y.set_value(fy)
      @forward_z.set_value(fz)
      @up_x.set_value(ux)
      @up_y.set_value(uy)
      @up_z.set_value(uz)
      self
    end

    def set_velocity(vx : Float32, vy : Float32, vz : Float32) : self
      @velocity_x.set_value(vx)
      @velocity_y.set_value(vy)
      @velocity_z.set_value(vz)
      self
    end

    def position_at(time : Float64 = 0.0) : DSP::Vec3
      DSP::Vec3.new(@position_x.value_at(time), @position_y.value_at(time), @position_z.value_at(time))
    end

    def forward_at(time : Float64 = 0.0) : DSP::Vec3
      DSP::Vec3.new(@forward_x.value_at(time), @forward_y.value_at(time), @forward_z.value_at(time))
    end

    def up_at(time : Float64 = 0.0) : DSP::Vec3
      DSP::Vec3.new(@up_x.value_at(time), @up_y.value_at(time), @up_z.value_at(time))
    end

    def velocity_at(time : Float64 = 0.0) : DSP::Vec3
      DSP::Vec3.new(@velocity_x.value_at(time), @velocity_y.value_at(time), @velocity_z.value_at(time))
    end

    def position_value : Tuple(Float32, Float32, Float32)
      v = position_at(0.0)
      {v.x, v.y, v.z}
    end

    def forward_value : Tuple(Float32, Float32, Float32)
      v = forward_at(0.0)
      {v.x, v.y, v.z}
    end

    def up_value : Tuple(Float32, Float32, Float32)
      v = up_at(0.0)
      {v.x, v.y, v.z}
    end

    def clone : AudioListener
      copy = AudioListener.new
      copy.copy_from(self)
      copy
    end

    protected def copy_from(other : AudioListener) : Nil
      @position_x = other.position_x.clone_for_node(ParamId::LISTENER_NODE_ID)
      @position_y = other.position_y.clone_for_node(ParamId::LISTENER_NODE_ID)
      @position_z = other.position_z.clone_for_node(ParamId::LISTENER_NODE_ID)
      @forward_x = other.forward_x.clone_for_node(ParamId::LISTENER_NODE_ID)
      @forward_y = other.forward_y.clone_for_node(ParamId::LISTENER_NODE_ID)
      @forward_z = other.forward_z.clone_for_node(ParamId::LISTENER_NODE_ID)
      @up_x = other.up_x.clone_for_node(ParamId::LISTENER_NODE_ID)
      @up_y = other.up_y.clone_for_node(ParamId::LISTENER_NODE_ID)
      @up_z = other.up_z.clone_for_node(ParamId::LISTENER_NODE_ID)
      @velocity_x = other.velocity_x.clone_for_node(ParamId::LISTENER_NODE_ID)
      @velocity_y = other.velocity_y.clone_for_node(ParamId::LISTENER_NODE_ID)
      @velocity_z = other.velocity_z.clone_for_node(ParamId::LISTENER_NODE_ID)
    end
  end

  # Periodic waveform generator node.
  class OscillatorNode < AudioScheduledSourceNode
    property waveform : Waveform
    getter frequency : AudioParam
    getter detune : AudioParam

    def initialize(node_id : Int32, context : AudioContext, @waveform : Waveform = Waveform::Sine)
      super(node_id, context)
      nyquist = Math.max(context.sample_rate.to_f32 * 0.5_f32, 1.0_f32)
      @frequency = AudioParam.new(
        440.0_f32,
        min_value: -nyquist,
        max_value: nyquist,
        owner_node_id: node_id,
        param_key: "frequency",
        context: context
      )
      @detune = AudioParam.new(
        0.0_f32,
        min_value: -DETUNE_NOMINAL_LIMIT,
        max_value: DETUNE_NOMINAL_LIMIT,
        owner_node_id: node_id,
        param_key: "detune",
        context: context
      )
    end

    def number_of_inputs : Int32
      0
    end

    def number_of_outputs : Int32
      1
    end

    # ameba:disable Naming/AccessorMethodName
    def set_type(waveform : Waveform) : self
      @waveform = waveform
      self
    end

    # ameba:disable Naming/AccessorMethodName
    def set_periodic_wave(wave : PeriodicWave) : self
      @waveform = Waveform.custom(wave)
      self
    end

    def param(name : String) : AudioParam?
      case name
      when "frequency" then @frequency
      when "detune"    then @detune
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = OscillatorNode.new(@node_id, ctx, @waveform)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_schedule_from(self)
      copy
    end

    protected def copy_schedule_from(other : OscillatorNode) : Nil
      @frequency = other.frequency.clone_for_node(@node_id)
      @frequency.bind_context(@context)
      @detune = other.detune.clone_for_node(@node_id)
      @detune.bind_context(@context)
      @start_time = other.start_time
      @stop_time = other.stop_time
      @start_scheduled = other.start_scheduled?
      @stop_scheduled = other.stop_scheduled?
      @ended = other.ended?
    end
  end

  # Constant DC offset source node.
  class ConstantSourceNode < AudioScheduledSourceNode
    getter offset : AudioParam

    def initialize(node_id : Int32, context : AudioContext, initial_offset : Float32 = 1.0_f32)
      super(node_id, context)
      @offset = AudioParam.new(initial_offset, owner_node_id: node_id, param_key: "offset", context: context)
    end

    def number_of_inputs : Int32
      0
    end

    def number_of_outputs : Int32
      1
    end

    def param(name : String) : AudioParam?
      name == "offset" ? @offset : nil
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = ConstantSourceNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_schedule_from(self)
      copy
    end

    protected def copy_schedule_from(other : ConstantSourceNode) : Nil
      @offset = other.offset.clone_for_node(@node_id)
      @offset.bind_context(@context)
      @start_time = other.start_time
      @stop_time = other.stop_time
      @start_scheduled = other.start_scheduled?
      @stop_scheduled = other.stop_scheduled?
      @ended = other.ended?
    end
  end

  # In-memory PCM buffer playback source node.
  class AudioBufferSourceNode < AudioScheduledSourceNode
    getter buffer : AudioBuffer? = nil
    getter acquired_buffer : AudioBuffer? = nil
    getter playback_rate : AudioParam
    getter detune : AudioParam
    property? loop : Bool = false
    getter loop_start : Float64 = 0.0
    getter loop_end : Float64 = 0.0
    getter offset : Float64 = 0.0
    getter duration : Float64? = nil
    getter? buffer_assigned : Bool = false

    def initialize(node_id : Int32, context : AudioContext)
      super(node_id, context)
      @playback_rate = AudioParam.new(
        1.0_f32,
        min_value: -Float32::MAX,
        max_value: Float32::MAX,
        automation_rate: AutomationRate::KRate,
        fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id,
        param_key: "playbackRate",
        context: context
      )
      @detune = AudioParam.new(
        0.0_f32,
        min_value: -Float32::MAX,
        max_value: Float32::MAX,
        automation_rate: AutomationRate::KRate,
        fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id,
        param_key: "detune",
        context: context
      )
    end

    def number_of_inputs : Int32
      0
    end

    def number_of_outputs : Int32
      1
    end

    def buffer=(buf : AudioBuffer?) : AudioBuffer?
      if buf.nil?
        @buffer = nil
        return
      end
      raise GraphError.new(GraphError::Kind::InvalidState) if @buffer_assigned

      @buffer_assigned = true
      @buffer = buf
      @acquired_buffer = buf if @start_scheduled
      buf
    end

    def clear_buffer : Nil
      @buffer = nil
    end

    def loop_start=(seconds : Float64) : Float64
      raise GraphError.new(GraphError::Kind::InvalidLoopRange) unless seconds.finite?

      @loop_start = seconds
    end

    def loop_end=(seconds : Float64) : Float64
      raise GraphError.new(GraphError::Kind::InvalidLoopRange) unless seconds.finite?

      @loop_end = seconds
    end

    def set_loop_range(start_seconds : Float64, end_seconds : Float64) : self
      unless start_seconds.finite? && end_seconds.finite?
        raise GraphError.new(GraphError::Kind::InvalidLoopRange)
      end
      @loop_start = start_seconds
      @loop_end = end_seconds
      self
    end

    def loop_range : Tuple(Float64, Float64)?
      return if @loop_start == 0.0 && @loop_end == 0.0

      {@loop_start, @loop_end}
    end

    def render_buffer : AudioBuffer?
      @start_scheduled ? @acquired_buffer : @buffer
    end

    def start(when_time : Float64 = 0.0, offset : Float64 = 0.0, duration : Float64? = nil) : self
      validate_source_time!(when_time)
      validate_source_time!(offset)
      if dur = duration
        validate_source_time!(dur)
      end
      raise GraphError.new(GraphError::Kind::SourceAlreadyStarted) if @start_scheduled

      @start_time = Math.max(when_time, 0.0)
      @start_scheduled = true
      @acquired_buffer = @buffer
      @ended = false
      @offset = Math.max(offset, 0.0)
      @duration = duration
      self
    end

    def stop(when_time : Float64 = 0.0) : self
      validate_source_time!(when_time)
      raise GraphError.new(GraphError::Kind::SourceNotStarted) unless @start_scheduled
      return self if @ended

      @stop_time = Math.max(when_time, 0.0)
      @stop_scheduled = true
      self
    end

    def param(name : String) : AudioParam?
      case name
      when "playbackRate", "playback_rate" then @playback_rate
      when "detune"                        then @detune
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = AudioBufferSourceNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_state_from(self)
      copy
    end

    protected def copy_state_from(other : AudioBufferSourceNode) : Nil
      @buffer = other.buffer
      @acquired_buffer = other.acquired_buffer
      @buffer_assigned = other.buffer_assigned?
      @playback_rate = other.playback_rate.clone_for_node(@node_id)
      @detune = other.detune.clone_for_node(@node_id)
      @loop = other.loop?
      @loop_start = other.loop_start
      @loop_end = other.loop_end
      @start_time = other.start_time
      @stop_time = other.stop_time
      @offset = other.offset
      @duration = other.duration
      @start_scheduled = other.start_scheduled?
      @stop_scheduled = other.stop_scheduled?
      @ended = other.ended?
    end
  end

  # Wraps a `Garnet::Audio::Sound` or raw PCM `AudioBuffer` as a WebAudio source node.
  class SoundDataSourceNode < AudioScheduledSourceNode
    getter buffer : AudioBuffer

    def initialize(node_id : Int32, context : AudioContext, @buffer : AudioBuffer)
      super(node_id, context)
    end

    def number_of_inputs : Int32
      0
    end

    def number_of_outputs : Int32
      1
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = SoundDataSourceNode.new(@node_id, ctx, @buffer)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_schedule_from(self)
      copy
    end

    protected def copy_schedule_from(other : SoundDataSourceNode) : Nil
      @start_time = other.start_time
      @stop_time = other.stop_time
      @start_scheduled = other.start_scheduled?
      @stop_scheduled = other.stop_scheduled?
      @ended = other.ended?
    end
  end

  # Parameter descriptor for `AudioWorkletNode`.
  struct AudioWorkletParameterDescriptor
    getter name : String
    getter default_value : Float32
    getter min_value : Float32
    getter max_value : Float32
    getter automation_rate : AutomationRate

    def initialize(
      @name : String,
      @default_value : Float32 = 0.0_f32,
      @min_value : Float32 = -Float32::MAX,
      @max_value : Float32 = Float32::MAX,
      @automation_rate : AutomationRate = AutomationRate::ARate,
    )
    end
  end

  # Configuration options for `AudioWorkletNode`.
  struct AudioWorkletNodeOptions
    getter number_of_inputs : Int32
    getter number_of_outputs : Int32
    getter output_channel_count : Array(Int32)?
    getter parameter_descriptors : Array(AudioWorkletParameterDescriptor)
    getter parameter_data : Hash(String, Float32)
    getter processor_options : Hash(String, String)

    def initialize(
      @number_of_inputs : Int32 = 1,
      @number_of_outputs : Int32 = 1,
      @output_channel_count : Array(Int32)? = nil,
      @parameter_descriptors : Array(AudioWorkletParameterDescriptor) = [] of AudioWorkletParameterDescriptor,
      @parameter_data : Hash(String, Float32) = {} of String => Float32,
      @processor_options : Hash(String, String) = {} of String => String,
    )
    end
  end

  # Abstract custom DSP processor operating on 128-sample WebAudio render quanta.
  # Override either the 3-argument `process(inputs, outputs, parameters)` or the
  # 4-argument `process(inputs, outputs, parameters, scope)` to inspect
  # `WorkletScope` (`current_frame`, `current_time`, `sample_rate`).
  abstract class AudioWorkletProcessor
    property port : WorkletPort = WorkletPort.new

    # Processes a single 128-sample render quantum.
    # Return `true` to continue processing subsequent quanta, or `false` to stop.
    abstract def process(
      inputs : Array(Array(Slice(Float32))),
      outputs : Array(Array(Slice(Float32))),
      parameters : Hash(String, Slice(Float32)),
    ) : Bool

    # Scope-aware render-quantum entry point. Defaults to calling the 3-argument
    # `process` overload so existing subclasses remain compatible.
    def process(
      inputs : Array(Array(Slice(Float32))),
      outputs : Array(Array(Slice(Float32))),
      parameters : Hash(String, Slice(Float32)),
      scope : WorkletScope,
    ) : Bool
      _ = scope
      process(inputs, outputs, parameters)
    end
  end

  # Custom render-quantum DSP node backed by an `AudioWorkletProcessor`.
  class AudioWorkletNode < AudioNode
    getter processor : AudioWorkletProcessor
    getter input_count : Int32
    getter output_count : Int32
    getter output_channel_count : Array(Int32)?
    getter parameters : Hash(String, AudioParam)
    getter processor_options : Hash(String, String)
    getter port : WorkletPort
    property? active : Bool = true
    @on_processor_error : (Exception -> Nil)? = nil

    def initialize(
      node_id : Int32,
      context : AudioContext,
      @processor : AudioWorkletProcessor,
      options : AudioWorkletNodeOptions = AudioWorkletNodeOptions.new,
    )
      super(node_id, context)
      validate_worklet_options!(options)
      @input_count = options.number_of_inputs
      @output_count = options.number_of_outputs
      @output_channel_count = resolve_output_channel_count(options)
      @processor_options = options.processor_options.dup
      @port, proc_port = WorkletPort.create_pair
      @processor.port = proc_port
      @parameters = {} of String => AudioParam
      options.parameter_descriptors.each do |desc|
        initial = options.parameter_data.fetch(desc.name, desc.default_value)
        @parameters[desc.name] = AudioParam.new(
          initial,
          min_value: desc.min_value,
          max_value: desc.max_value,
          automation_rate: desc.automation_rate,
          fixed_automation_rate: desc.automation_rate,
          owner_node_id: node_id,
          param_key: desc.name,
          context: context
        )
      end
    end

    def on_processor_error(&block : Exception -> Nil) : self
      @on_processor_error = block
      self
    end

    protected def handle_processor_error(ex : Exception) : Nil
      @active = false
      @on_processor_error.try(&.call(ex))
    end

    def number_of_inputs : Int32
      @input_count
    end

    def number_of_outputs : Int32
      @output_count
    end

    def param(name : String) : AudioParam?
      @parameters[name]?
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      opts = AudioWorkletNodeOptions.new(
        number_of_inputs: @input_count,
        number_of_outputs: @output_count,
        output_channel_count: @output_channel_count.try(&.dup),
        processor_options: @processor_options.dup
      )
      copy = AudioWorkletNode.new(@node_id, ctx, @processor, opts)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_params_from(@parameters, @active)
      copy
    end

    protected def copy_params_from(params : Hash(String, AudioParam), active : Bool) : Nil
      @active = active
      @parameters.clear
      params.each do |name, param|
        @parameters[name] = param.clone_for_node(@node_id)
      end
    end

    private def resolve_output_channel_count(options : AudioWorkletNodeOptions) : Array(Int32)?
      explicit = options.output_channel_count
      if explicit.nil? && options.number_of_inputs == 1 && options.number_of_outputs == 1
        nil
      else
        explicit ? explicit.dup : Array(Int32).new(options.number_of_outputs, 1)
      end
    end

    private def validate_worklet_options!(options : AudioWorkletNodeOptions) : Nil
      if options.number_of_inputs < 0 || options.number_of_inputs > 32 ||
         options.number_of_outputs < 0 || options.number_of_outputs > 32 ||
         (options.number_of_inputs == 0 && options.number_of_outputs == 0)
        raise GraphError.new(GraphError::Kind::InvalidAudioWorkletOptions)
      end

      if counts = options.output_channel_count
        if counts.size != options.number_of_outputs || counts.any? { |count| !(1..32).includes?(count) }
          raise GraphError.new(GraphError::Kind::InvalidAudioWorkletOptions)
        end
      end

      validate_descriptors!(options.parameter_descriptors, options.parameter_data)
    end

    private def validate_descriptors!(
      descriptors : Array(AudioWorkletParameterDescriptor),
      param_data : Hash(String, Float32),
    ) : Nil
      seen = Set(String).new
      by_name = {} of String => AudioWorkletParameterDescriptor
      descriptors.each do |desc|
        validate_descriptor!(desc, seen)
        seen << desc.name
        by_name[desc.name] = desc
      end

      param_data.each do |name, val|
        desc = by_name[name]?
        if desc.nil? || !val.finite? || val < desc.min_value || val > desc.max_value
          raise GraphError.new(GraphError::Kind::InvalidAudioWorkletOptions)
        end
      end
    end

    private def validate_descriptor!(desc : AudioWorkletParameterDescriptor, seen : Set(String)) : Nil
      invalid = desc.name.empty? || seen.includes?(desc.name) ||
                !desc.default_value.finite? || !desc.min_value.finite? || !desc.max_value.finite? ||
                desc.min_value > desc.default_value || desc.default_value > desc.max_value
      raise GraphError.new(GraphError::Kind::InvalidAudioWorkletOptions) if invalid
    end
  end

  # Linear amplitude scaling node.
  class GainNode < AudioNode
    getter gain : AudioParam

    def initialize(node_id : Int32, context : AudioContext, initial_gain : Float32 = 1.0_f32)
      super(node_id, context)
      @gain = AudioParam.new(initial_gain, owner_node_id: node_id, param_key: "gain", context: context)
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def param(name : String) : AudioParam?
      name == "gain" ? @gain : nil
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = GainNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_gain_from(@gain)
      copy
    end

    protected def copy_gain_from(other : AudioParam) : Nil
      @gain = other.clone_for_node(@node_id)
    end
  end

  # Second-order biquad filter node supporting all 8 standard WebAudio filter types.
  class BiquadFilterNode < AudioNode
    property filter_type : BiquadFilterType
    getter frequency : AudioParam
    getter detune : AudioParam
    getter q : AudioParam
    getter gain : AudioParam

    def initialize(
      node_id : Int32,
      context : AudioContext,
      @filter_type : BiquadFilterType = BiquadFilterType::Lowpass,
    )
      super(node_id, context)
      nyquist = Math.max(context.sample_rate.to_f32 * 0.5_f32, 1.0_f32)
      @frequency = AudioParam.new(
        350.0_f32,
        min_value: 0.0_f32,
        max_value: nyquist,
        owner_node_id: node_id,
        param_key: "frequency",
        context: context
      )
      @detune = AudioParam.new(
        0.0_f32,
        min_value: -DETUNE_NOMINAL_LIMIT,
        max_value: DETUNE_NOMINAL_LIMIT,
        owner_node_id: node_id,
        param_key: "detune",
        context: context
      )
      @q = AudioParam.new(1.0_f32, owner_node_id: node_id, param_key: "q", context: context)
      @gain = AudioParam.new(
        0.0_f32,
        min_value: -40.0_f32,
        max_value: 40.0_f32,
        owner_node_id: node_id,
        param_key: "filter_gain",
        context: context
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    # ameba:disable Naming/AccessorMethodName
    def set_type(kind : BiquadFilterType) : self
      @filter_type = kind
      self
    end

    def param(name : String) : AudioParam?
      case name
      when "frequency"                         then @frequency
      when "detune"                            then @detune
      when "Q", "q"                            then @q
      when "gain", "filterGain", "filter_gain" then @gain
      end
    end

    def get_frequency_response(
      frequency_hz : Indexable(Float32),
      mag_response : Slice(Float32),
      phase_response : Slice(Float32),
    ) : Nil
      if frequency_hz.size != mag_response.size || frequency_hz.size != phase_response.size
        raise GraphError.new(GraphError::Kind::InvalidFrequencyResponse)
      end

      sr = @context.sample_rate
      eff_freq = @frequency.value * (2.0_f32 ** (@detune.value / 1200.0_f32))
      coeffs = DSP::BiquadCoefficients.compute(@filter_type, eff_freq, @q.value, @gain.value, sr.to_f64)
      frequency_hz.size.times do |i|
        mag, phase = coeffs.frequency_response(frequency_hz[i], sr.to_f32)
        mag_response[i] = mag
        phase_response[i] = phase
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = BiquadFilterNode.new(@node_id, ctx, @filter_type)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_params_from(self)
      copy
    end

    protected def copy_params_from(other : BiquadFilterNode) : Nil
      @frequency = other.frequency.clone_for_node(@node_id)
      @detune = other.detune.clone_for_node(@node_id)
      @q = other.q.clone_for_node(@node_id)
      @gain = other.gain.clone_for_node(@node_id)
    end
  end

  # Arbitrary-order Infinite Impulse Response filter node with pole stability checks.
  class IIRFilterNode < AudioNode
    getter feedforward : Array(Float32)
    getter feedback : Array(Float32)

    def initialize(
      node_id : Int32,
      context : AudioContext,
      feedforward : Indexable(Float32),
      feedback : Indexable(Float32),
    )
      super(node_id, context)
      ff = feedforward.map(&.to_f32)
      fb = feedback.map(&.to_f32)
      DSP.validate_iir_coefficients!(ff, fb)
      @feedforward = ff
      @feedback = fb
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def set_coefficients(feedforward : Indexable(Float32), feedback : Indexable(Float32)) : self
      ff = feedforward.map(&.to_f32)
      fb = feedback.map(&.to_f32)
      DSP.validate_iir_coefficients!(ff, fb)
      @feedforward = ff
      @feedback = fb
      self
    end

    def get_frequency_response(
      frequency_hz : Indexable(Float32),
      mag_response : Slice(Float32),
      phase_response : Slice(Float32),
    ) : Nil
      if frequency_hz.size != mag_response.size || frequency_hz.size != phase_response.size
        raise GraphError.new(GraphError::Kind::InvalidFrequencyResponse)
      end

      sr = @context.sample_rate.to_f32
      frequency_hz.size.times do |i|
        mag, phase = DSP.iir_frequency_response(@feedforward, @feedback, frequency_hz[i], sr)
        mag_response[i] = mag
        phase_response[i] = phase
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = IIRFilterNode.new(@node_id, ctx, @feedforward, @feedback)
      copy.label = @label
      copy.channel_config = @channel_config
      copy
    end
  end

  # Fractional-sample delay line node (also breaks feedback cycles per WebAudio spec).
  class DelayNode < AudioNode
    getter delay_time : AudioParam
    getter max_delay_time : Float64

    def initialize(node_id : Int32, context : AudioContext, max_delay_time : Float64 = 1.0)
      super(node_id, context)
      if !max_delay_time.finite? || max_delay_time <= 0.0 || max_delay_time >= 180.0
        raise GraphError.new(GraphError::Kind::InvalidDelayTime)
      end
      @max_delay_time = max_delay_time
      @delay_time = AudioParam.new(
        0.0_f32,
        min_value: 0.0_f32,
        max_value: max_delay_time.to_f32,
        owner_node_id: node_id,
        param_key: "delayTime",
        context: context
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def param(name : String) : AudioParam?
      case name
      when "delayTime", "delay_time" then @delay_time
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = DelayNode.new(@node_id, ctx, @max_delay_time)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_delay_from(@delay_time)
      copy
    end

    protected def copy_delay_from(other : AudioParam) : Nil
      @delay_time = other.clone_for_node(@node_id)
    end
  end

  # Soft-knee dynamics compressor node with lookahead pre-delay and reduction metering.
  class DynamicsCompressorNode < AudioNode
    getter threshold : AudioParam
    getter knee : AudioParam
    getter ratio : AudioParam
    getter attack : AudioParam
    getter release : AudioParam
    property reduction : Float32 = 0.0_f32

    def initialize(node_id : Int32, context : AudioContext)
      super(
        node_id,
        context,
        ChannelConfig.new(2, ChannelCountMode::ClampedMax, ChannelInterpretation::Speakers)
      )
      @threshold = AudioParam.new(
        -24.0_f32, min_value: -100.0_f32, max_value: 0.0_f32,
        automation_rate: AutomationRate::KRate, fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id, param_key: "threshold", context: context
      )
      @knee = AudioParam.new(
        30.0_f32, min_value: 0.0_f32, max_value: 40.0_f32,
        automation_rate: AutomationRate::KRate, fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id, param_key: "knee", context: context
      )
      @ratio = AudioParam.new(
        12.0_f32, min_value: 1.0_f32, max_value: 20.0_f32,
        automation_rate: AutomationRate::KRate, fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id, param_key: "ratio", context: context
      )
      @attack = AudioParam.new(
        0.003_f32, min_value: 0.0_f32, max_value: 1.0_f32,
        automation_rate: AutomationRate::KRate, fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id, param_key: "attack", context: context
      )
      @release = AudioParam.new(
        0.25_f32, min_value: 0.0_f32, max_value: 1.0_f32,
        automation_rate: AutomationRate::KRate, fixed_automation_rate: AutomationRate::KRate,
        owner_node_id: node_id, param_key: "release", context: context
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def param(name : String) : AudioParam?
      case name
      when "threshold" then @threshold
      when "knee"      then @knee
      when "ratio"     then @ratio
      when "attack"    then @attack
      when "release"   then @release
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = DynamicsCompressorNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_params_from(self)
      copy
    end

    protected def copy_params_from(other : DynamicsCompressorNode) : Nil
      @threshold = other.threshold.clone_for_node(@node_id)
      @knee = other.knee.clone_for_node(@node_id)
      @ratio = other.ratio.clone_for_node(@node_id)
      @attack = other.attack.clone_for_node(@node_id)
      @release = other.release.clone_for_node(@node_id)
      @reduction = other.reduction
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      _ = channel_interpretation
      if channel_count > 2 || channel_count_mode.max?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
    end
  end

  # Nonlinear waveshaping distortion node with optional 2x / 4x oversampling.
  class WaveShaperNode < AudioNode
    getter curve : Slice(Float32)? = nil
    property oversample : OversampleType = OversampleType::None

    def initialize(node_id : Int32, context : AudioContext)
      super(node_id, context)
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def curve=(values : Indexable(Float32)?) : Slice(Float32)?
      if values.nil?
        @curve = nil
        return
      end
      if values.size < 2 || values.any? { |sample| !sample.finite? }
        raise GraphError.new(GraphError::Kind::InvalidWaveShaperCurve)
      end
      slice = Slice(Float32).new(values.size) { |i| values[i].to_f32 }
      @curve = slice
    end

    def clear_curve : Nil
      @curve = nil
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = WaveShaperNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.oversample = @oversample
      if c = @curve
        copy.curve = c
      end
      copy
    end
  end

  # Linear convolution node (reverb / cabinet simulation) for 1, 2, or 4-channel IRs.
  class ConvolverNode < AudioNode
    getter buffer : AudioBuffer? = nil
    property? normalize : Bool = true
    getter? buffer_normalize : Bool = true

    def initialize(node_id : Int32, context : AudioContext)
      super(
        node_id,
        context,
        ChannelConfig.new(2, ChannelCountMode::ClampedMax, ChannelInterpretation::Speakers)
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def buffer=(buf : AudioBuffer?) : AudioBuffer?
      if buf.nil?
        @buffer = nil
        return
      end
      valid_ch = buf.number_of_channels == 1 || buf.number_of_channels == 2 || buf.number_of_channels == 4
      if !valid_ch || buf.length == 0 || buf.sample_rate != @context.sample_rate
        raise GraphError.new(GraphError::Kind::InvalidConvolverBuffer)
      end
      @buffer = buf
      @buffer_normalize = @normalize
      buf
    end

    def clear_buffer : Nil
      @buffer = nil
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = ConvolverNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.normalize = @normalize
      copy.copy_buffer_from(@buffer, @buffer_normalize)
      copy
    end

    protected def copy_buffer_from(buf : AudioBuffer?, buf_norm : Bool) : Nil
      @buffer = buf
      @buffer_normalize = buf_norm
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      _ = channel_interpretation
      if channel_count > 2 || channel_count_mode.max?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
    end
  end

  # Equal-power stereo panning node.
  class StereoPannerNode < AudioNode
    getter pan : AudioParam

    def initialize(node_id : Int32, context : AudioContext, initial_pan : Float32 = 0.0_f32)
      super(
        node_id,
        context,
        ChannelConfig.new(2, ChannelCountMode::ClampedMax, ChannelInterpretation::Speakers)
      )
      @pan = AudioParam.new(
        initial_pan,
        min_value: -1.0_f32,
        max_value: 1.0_f32,
        owner_node_id: node_id,
        param_key: "pan",
        context: context
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def param(name : String) : AudioParam?
      name == "pan" ? @pan : nil
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = StereoPannerNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_pan_from(@pan)
      copy
    end

    protected def copy_pan_from(other : AudioParam) : Nil
      @pan = other.clone_for_node(@node_id)
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      _ = channel_interpretation
      if channel_count > 2 || channel_count_mode.max?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
    end
  end

  # 3D spatialization node with distance attenuation and directional cones.
  class PannerNode < AudioNode
    getter position_x : AudioParam
    getter position_y : AudioParam
    getter position_z : AudioParam
    getter orientation_x : AudioParam
    getter orientation_y : AudioParam
    getter orientation_z : AudioParam
    getter velocity_x : AudioParam
    getter velocity_y : AudioParam
    getter velocity_z : AudioParam
    getter panning_model : PanningModel = PanningModel::EqualPower
    property distance_model : DistanceModel = DistanceModel::Inverse
    getter ref_distance : Float32 = 1.0_f32
    getter max_distance : Float32 = 10_000.0_f32
    getter rolloff_factor : Float32 = 1.0_f32
    getter cone_inner_angle : Float32 = 360.0_f32
    getter cone_outer_angle : Float32 = 360.0_f32
    getter cone_outer_gain : Float32 = 0.0_f32

    def initialize(node_id : Int32, context : AudioContext)
      super(
        node_id,
        context,
        ChannelConfig.new(2, ChannelCountMode::ClampedMax, ChannelInterpretation::Speakers)
      )
      @position_x = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "positionX", context: context)
      @position_y = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "positionY", context: context)
      @position_z = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "positionZ", context: context)
      @orientation_x = AudioParam.new(1.0_f32, owner_node_id: node_id, param_key: "orientationX", context: context)
      @orientation_y = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "orientationY", context: context)
      @orientation_z = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "orientationZ", context: context)
      @velocity_x = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "velocityX", context: context)
      @velocity_y = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "velocityY", context: context)
      @velocity_z = AudioParam.new(0.0_f32, owner_node_id: node_id, param_key: "velocityZ", context: context)
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def set_position(x : Float32, y : Float32, z : Float32) : self
      @position_x.set_value(x)
      @position_y.set_value(y)
      @position_z.set_value(z)
      self
    end

    def set_orientation(x : Float32, y : Float32, z : Float32) : self
      @orientation_x.set_value(x)
      @orientation_y.set_value(y)
      @orientation_z.set_value(z)
      self
    end

    def set_velocity(vx : Float32, vy : Float32, vz : Float32) : self
      @velocity_x.set_value(vx)
      @velocity_y.set_value(vy)
      @velocity_z.set_value(vz)
      self
    end

    def panning_model=(model : PanningModel) : PanningModel
      @panning_model = model
      # W3C WebAudio §1.28: HRTF panner params are restricted to k-rate
      fixed = model.hrtf? ? AutomationRate::KRate : nil
      [@position_x, @position_y, @position_z, @orientation_x, @orientation_y, @orientation_z].each do |param|
        param.fixed_automation_rate = fixed
      end
      model
    end

    def ref_distance=(distance : Float32) : Float32
      if !distance.finite? || distance < 0.0_f32
        raise GraphError.new(GraphError::Kind::InvalidPannerConfig)
      end
      @ref_distance = distance
    end

    def max_distance=(distance : Float32) : Float32
      if !distance.finite? || distance <= 0.0_f32
        raise GraphError.new(GraphError::Kind::InvalidPannerConfig)
      end
      @max_distance = distance
    end

    def rolloff_factor=(factor : Float32) : Float32
      if !factor.finite? || factor < 0.0_f32
        raise GraphError.new(GraphError::Kind::InvalidPannerConfig)
      end
      @rolloff_factor = factor
    end

    def cone_inner_angle=(degrees : Float32) : Float32
      validate_angle!(degrees)
      @cone_inner_angle = degrees
    end

    def cone_outer_angle=(degrees : Float32) : Float32
      validate_angle!(degrees)
      @cone_outer_angle = degrees
    end

    def cone_outer_gain=(gain : Float32) : Float32
      if !gain.finite? || gain < 0.0_f32 || gain > 1.0_f32
        raise GraphError.new(GraphError::Kind::InvalidPannerConfig)
      end
      @cone_outer_gain = gain
    end

    def param(name : String) : AudioParam?
      case name
      when "positionX", "position_x"       then @position_x
      when "positionY", "position_y"       then @position_y
      when "positionZ", "position_z"       then @position_z
      when "orientationX", "orientation_x" then @orientation_x
      when "orientationY", "orientation_y" then @orientation_y
      when "orientationZ", "orientation_z" then @orientation_z
      when "velocityX", "velocity_x"       then @velocity_x
      when "velocityY", "velocity_y"       then @velocity_y
      when "velocityZ", "velocity_z"       then @velocity_z
      end
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = PannerNode.new(@node_id, ctx)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.copy_state_from(self)
      copy
    end

    protected def copy_state_from(other : PannerNode) : Nil
      @position_x = other.position_x.clone_for_node(@node_id)
      @position_y = other.position_y.clone_for_node(@node_id)
      @position_z = other.position_z.clone_for_node(@node_id)
      @orientation_x = other.orientation_x.clone_for_node(@node_id)
      @orientation_y = other.orientation_y.clone_for_node(@node_id)
      @orientation_z = other.orientation_z.clone_for_node(@node_id)
      @velocity_x = other.velocity_x.clone_for_node(@node_id)
      @velocity_y = other.velocity_y.clone_for_node(@node_id)
      @velocity_z = other.velocity_z.clone_for_node(@node_id)
      @panning_model = other.panning_model
      @distance_model = other.distance_model
      @ref_distance = other.ref_distance
      @max_distance = other.max_distance
      @rolloff_factor = other.rolloff_factor
      @cone_inner_angle = other.cone_inner_angle
      @cone_outer_angle = other.cone_outer_angle
      @cone_outer_gain = other.cone_outer_gain
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      _ = channel_interpretation
      if channel_count > 2 || channel_count_mode.max?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
    end

    private def validate_angle!(degrees : Float32) : Nil
      if !degrees.finite? || degrees < 0.0_f32 || degrees > 360.0_f32
        raise GraphError.new(GraphError::Kind::InvalidPannerConfig)
      end
    end
  end

  # Real-time time-domain and FFT frequency-domain analyzer pass-through node.
  class AnalyserNode < AudioNode
    getter state : DSP::AnalyserState

    def initialize(node_id : Int32, context : AudioContext, fft_size : Int32 = 2048)
      super(node_id, context)
      @state = DSP::AnalyserState.new(fft_size)
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      1
    end

    def fft_size : Int32
      @state.fft_size
    end

    def fft_size=(size : Int32) : Int32
      if !(32..32_768).includes?(size) || (size & (size - 1)) != 0
        raise GraphError.new(GraphError::Kind::InvalidAnalyserConfig)
      end
      @state.resize(size)
      size
    end

    def frequency_bin_count : Int32
      @state.frequency_bin_count
    end

    def min_decibels : Float32
      @state.min_decibels
    end

    def min_decibels=(db : Float32) : Float32
      if !db.finite? || db >= @state.max_decibels
        raise GraphError.new(GraphError::Kind::InvalidAnalyserConfig)
      end
      @state.min_decibels = db
    end

    def max_decibels : Float32
      @state.max_decibels
    end

    def max_decibels=(db : Float32) : Float32
      if !db.finite? || db <= @state.min_decibels
        raise GraphError.new(GraphError::Kind::InvalidAnalyserConfig)
      end
      @state.max_decibels = db
    end

    def smoothing_time_constant : Float32
      @state.smoothing_time_constant
    end

    def smoothing_time_constant=(value : Float32) : Float32
      if !value.finite? || value < 0.0_f32 || value > 1.0_f32
        raise GraphError.new(GraphError::Kind::InvalidAnalyserConfig)
      end
      @state.smoothing_time_constant = value
      @state.frequency_dirty = true
      value
    end

    def peak : Float32
      @state.peak
    end

    def rms : Float32
      @state.rms
    end

    def float_time_domain_data : Array(Float32)
      @state.time_domain_data
    end

    def byte_time_domain_data : Array(UInt8)
      @state.time_domain_data.map { |sample| DSP.sample_to_byte(sample) }
    end

    def float_frequency_data : Array(Float32)
      @state.frequency_data
    end

    def byte_frequency_data : Array(UInt8)
      min_db = @state.min_decibels
      max_db = @state.max_decibels
      @state.frequency_data.map { |decibels| DSP.decibels_to_byte(decibels, min_db, max_db) }
    end

    def get_float_time_domain_data(destination : Slice(Float32)) : Nil
      copy_available(float_time_domain_data, destination)
    end

    def get_byte_time_domain_data(destination : Slice(UInt8)) : Nil
      copy_available(byte_time_domain_data, destination)
    end

    def get_float_frequency_data(destination : Slice(Float32)) : Nil
      copy_available(float_frequency_data, destination)
    end

    def get_byte_frequency_data(destination : Slice(UInt8)) : Nil
      copy_available(byte_frequency_data, destination)
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = AnalyserNode.new(@node_id, ctx, fft_size)
      copy.label = @label
      copy.channel_config = @channel_config
      copy.state.min_decibels = @state.min_decibels
      copy.state.max_decibels = @state.max_decibels
      copy.state.smoothing_time_constant = @state.smoothing_time_constant
      copy
    end

    private def copy_available(source : Array(T), destination : Slice(T)) : Nil forall T
      count = Math.min(source.size, destination.size)
      count.times { |i| destination[i] = source[i] }
    end
  end

  # Splits an incoming multi-channel bus into discrete mono outputs.
  class ChannelSplitterNode < AudioNode
    getter output_count : Int32

    def initialize(node_id : Int32, context : AudioContext, outputs : Int32 = 6)
      unless (1..32).includes?(outputs)
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
      @output_count = outputs
      super(
        node_id,
        context,
        ChannelConfig.new(outputs, ChannelCountMode::Explicit, ChannelInterpretation::Discrete)
      )
    end

    def number_of_inputs : Int32
      1
    end

    def number_of_outputs : Int32
      @output_count
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = ChannelSplitterNode.new(@node_id, ctx, @output_count)
      copy.label = @label
      copy
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      if channel_count != @output_count ||
         !channel_count_mode.explicit? ||
         !channel_interpretation.discrete?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
    end
  end

  # Merges multiple mono input ports into a single multi-channel output bus.
  class ChannelMergerNode < AudioNode
    getter input_count : Int32

    def initialize(node_id : Int32, context : AudioContext, inputs : Int32 = 6)
      unless (1..32).includes?(inputs)
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
      @input_count = inputs
      super(
        node_id,
        context,
        ChannelConfig.new(1, ChannelCountMode::Explicit, ChannelInterpretation::Speakers)
      )
    end

    def number_of_inputs : Int32
      @input_count
    end

    def number_of_outputs : Int32
      1
    end

    def clone_for_context(ctx : AudioContext) : AudioNode
      copy = ChannelMergerNode.new(@node_id, ctx, @input_count)
      copy.label = @label
      copy
    end

    protected def validate_channel_config!(
      channel_count : Int32,
      channel_count_mode : ChannelCountMode,
      channel_interpretation : ChannelInterpretation,
    ) : Nil
      _ = channel_interpretation
      if channel_count != 1 || !channel_count_mode.explicit?
        raise GraphError.new(GraphError::Kind::InvalidChannelCount)
      end
    end
  end
end
