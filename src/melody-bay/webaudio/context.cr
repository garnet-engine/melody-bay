module MelodyBay
  struct NodeConnection
    getter source_id : Int32
    getter output : Int32
    getter destination_id : Int32
    getter input : Int32

    def initialize(@source_id : Int32, @output : Int32, @destination_id : Int32, @input : Int32)
    end
  end

  struct ParamConnection
    getter source_id : Int32
    getter output : Int32
    getter destination : ParamId

    def initialize(@source_id : Int32, @output : Int32, @destination : ParamId)
    end
  end

  # WebAudio graph container, node factory, connection manager, and streaming source.
  class AudioContext
    getter sample_rate : Int32
    getter current_time : Float64
    getter state : ContextState
    getter listener : AudioListener
    getter nodes : Array(AudioNode)
    getter connections : Array(NodeConnection)
    getter param_connections : Array(ParamConnection)

    def initialize(sample_rate : Int32 = 44_100, destination_channels : Int32 = 2)
      unless (3_000..384_000).includes?(sample_rate)
        raise GraphError.new(GraphError::Kind::InvalidAudioBuffer)
      end
      @sample_rate = sample_rate
      @current_time = 0.0
      @state = ContextState::Suspended
      @listener = AudioListener.new
      @nodes = [] of AudioNode
      @connections = [] of NodeConnection
      @param_connections = [] of ParamConnection
      @nodes << AudioDestinationNode.new(0, self, Math.max(destination_channels, 1))
    end

    def destination : AudioDestinationNode
      @nodes[0].as(AudioDestinationNode)
    end

    def render_quantum_size : Int32
      RENDER_QUANTUM_SIZE
    end

    def output_timestamp : AudioTimestamp
      AudioTimestamp.new(@current_time, @current_time)
    end

    def suspend : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      @state = ContextState::Suspended
    end

    def resume : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      @state = ContextState::Running
    end

    def close : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      @state = ContextState::Closed
    end

    def create_buffer(number_of_channels : Int32, length : Int32, sample_rate : Int32 = @sample_rate) : AudioBuffer
      AudioBuffer.new(number_of_channels, length, sample_rate)
    end

    def create_periodic_wave(
      real : Indexable(Float32),
      imag : Indexable(Float32),
      disable_normalization : Bool = false,
    ) : PeriodicWave
      PeriodicWave.new(real, imag, disable_normalization: disable_normalization)
    end

    def create_oscillator(waveform : Waveform = Waveform::Sine) : OscillatorNode
      push_node(OscillatorNode.new(@nodes.size, self, waveform))
    end

    def create_constant_source(offset : Float32 = 1.0_f32) : ConstantSourceNode
      push_node(ConstantSourceNode.new(@nodes.size, self, offset))
    end

    def create_buffer_source : AudioBufferSourceNode
      push_node(AudioBufferSourceNode.new(@nodes.size, self))
    end

    def create_sound_data_source(sound : Garnet::Audio::Sound) : SoundDataSourceNode
      create_sound_data_source(AudioBuffer.from_sound(sound))
    end

    def create_sound_data_source(buffer : AudioBuffer) : SoundDataSourceNode
      push_node(SoundDataSourceNode.new(@nodes.size, self, buffer))
    end

    def create_sound_data_source(
      samples : Slice(Float32),
      sample_rate : Int32 = @sample_rate,
      channels : Int32 = 2,
    ) : SoundDataSourceNode
      ch = Math.max(channels, 1)
      frames = samples.size // ch
      raise GraphError.new(GraphError::Kind::InvalidAudioBuffer) if frames <= 0

      planar = Array(Slice(Float32)).new(ch) do |channel_idx|
        Slice(Float32).new(frames) { |frame_idx| samples[frame_idx * ch + channel_idx] }
      end
      create_sound_data_source(AudioBuffer.build_unchecked(sample_rate, frames, planar))
    end

    def create_audio_worklet_node(
      processor : AudioWorkletProcessor,
      options : AudioWorkletNodeOptions = AudioWorkletNodeOptions.new,
    ) : AudioWorkletNode
      push_node(AudioWorkletNode.new(@nodes.size, self, processor, options))
    end

    def create_gain(gain : Float32 = 1.0_f32) : GainNode
      push_node(GainNode.new(@nodes.size, self, gain))
    end

    def create_biquad_filter(filter_type : BiquadFilterType = BiquadFilterType::Lowpass) : BiquadFilterNode
      push_node(BiquadFilterNode.new(@nodes.size, self, filter_type))
    end

    def create_iir_filter(feedforward : Indexable(Float32), feedback : Indexable(Float32)) : IIRFilterNode
      push_node(IIRFilterNode.new(@nodes.size, self, feedforward, feedback))
    end

    def create_delay(max_delay_time : Float64 = 1.0) : DelayNode
      push_node(DelayNode.new(@nodes.size, self, max_delay_time))
    end

    def create_dynamics_compressor : DynamicsCompressorNode
      push_node(DynamicsCompressorNode.new(@nodes.size, self))
    end

    def create_wave_shaper : WaveShaperNode
      push_node(WaveShaperNode.new(@nodes.size, self))
    end

    def create_convolver : ConvolverNode
      push_node(ConvolverNode.new(@nodes.size, self))
    end

    def create_stereo_panner(pan : Float32 = 0.0_f32) : StereoPannerNode
      push_node(StereoPannerNode.new(@nodes.size, self, pan))
    end

    def create_panner : PannerNode
      push_node(PannerNode.new(@nodes.size, self))
    end

    def create_analyser(fft_size : Int32 = 2048) : AnalyserNode
      node = AnalyserNode.new(@nodes.size, self)
      node.fft_size = fft_size if fft_size != 2048
      push_node(node)
    end

    def create_channel_splitter(outputs : Int32 = 6) : ChannelSplitterNode
      push_node(ChannelSplitterNode.new(@nodes.size, self, outputs))
    end

    def create_channel_merger(inputs : Int32 = 6) : ChannelMergerNode
      push_node(ChannelMergerNode.new(@nodes.size, self, inputs))
    end

    def label_node(node : AudioNode, label : String) : Nil
      validate_node_context!(node)
      if label.empty? || label.includes?('.') || label.includes?('#')
        raise GraphError.new(GraphError::Kind::InvalidNodeLabel)
      end
      duplicate = @nodes.any? { |existing| existing.node_id != node.node_id && existing.label == label }
      raise GraphError.new(GraphError::Kind::InvalidNodeLabel) if duplicate

      node.label = label
    end

    def node_info(node : AudioNode) : AudioNodeInfo
      validate_node_context!(node)
      node.info
    end

    def connect(
      source : AudioNode,
      destination : AudioNode,
      output : Int32 = 0,
      input : Int32 = 0,
    ) : Nil
      validate_node_context!(source)
      validate_node_context!(destination)
      validate_output_index!(source, output)
      validate_input_index!(destination, input)

      if (source.node_id == destination.node_id || has_path?(destination.node_id, source.node_id)) &&
         !cycle_contains_delay?(source.node_id, destination.node_id)
        raise GraphError.new(GraphError::Kind::Cycle)
      end

      conn = NodeConnection.new(source.node_id, output, destination.node_id, input)
      @connections << conn unless @connections.includes?(conn)
    end

    def connect(source : AudioNode, destination : AudioParam, output : Int32 = 0) : Nil
      validate_node_context!(source)
      validate_output_index!(source, output)
      validate_param_target!(destination)

      target_id = destination.owner_node_id
      if target_id != ParamId::LISTENER_NODE_ID &&
         (source.node_id == target_id || has_path?(target_id, source.node_id)) &&
         !cycle_contains_delay?(source.node_id, target_id)
        raise GraphError.new(GraphError::Kind::Cycle)
      end

      conn = ParamConnection.new(source.node_id, output, destination.id)
      @param_connections << conn unless @param_connections.includes?(conn)
    end

    def disconnect(
      source : AudioNode,
      destination : AudioNode,
      output : Int32 = 0,
      input : Int32 = 0,
    ) : Nil
      validate_node_context!(source)
      validate_node_context!(destination)
      validate_output_index!(source, output)
      validate_input_index!(destination, input)

      target = NodeConnection.new(source.node_id, output, destination.node_id, input)
      @connections.reject! { |conn| conn == target }
    end

    def disconnect(source : AudioNode, destination : AudioParam, output : Int32 = 0) : Nil
      validate_node_context!(source)
      validate_output_index!(source, output)
      validate_param_target!(destination)

      target = ParamConnection.new(source.node_id, output, destination.id)
      @param_connections.reject! { |conn| conn == target }
    end

    def disconnect_outputs(source : AudioNode) : Nil
      validate_node_context!(source)
      @connections.reject! { |conn| conn.source_id == source.node_id }
    end

    def disconnect_param_outputs(source : AudioNode) : Nil
      validate_node_context!(source)
      @param_connections.reject! { |conn| conn.source_id == source.node_id }
    end

    def renderer(sample_rate : Int32 = 48_000) : GraphAudioRenderer
      GraphAudioRenderer.new(compile, sample_rate)
    end

    def compile : CompiledGraph
      CompiledGraph.compile(self)
    end

    def clone : AudioContext
      copy = AudioContext.new(@sample_rate, destination.max_channel_count)
      copy.copy_graph_from(self)
      copy
    end

    protected def copy_graph_from(other : AudioContext) : Nil
      @current_time = other.current_time
      @state = other.state
      @listener = other.listener.clone
      @nodes.clear
      other.nodes.each do |node|
        @nodes << node.clone_for_context(self)
      end
      @connections = other.connections.dup
      @param_connections = other.param_connections.dup
    end

    # Internal offline render helper used by OfflineAudioContext.
    def render_offline_channels(sample_rate : Int32, frames : Int32, channels : Int32) : AudioBuffer
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?

      rate = Math.max(sample_rate, 1)
      ch_count = Math.max(channels, 1)
      compiled = compile
      compiled.destination_channels = ch_count
      runtime = compiled.create_runtime
      sample_dt = 1.0 / rate.to_f64
      rendered = Array(Slice(Float32)).new(ch_count) { Slice(Float32).new(frames, 0.0_f32) }

      frame_index = 0
      while frame_index < frames
        q_frames = Math.min(frames - frame_index, RENDER_QUANTUM_SIZE)
        q_start = frame_index.to_f64 * sample_dt
        quantum = compiled.render_bus_quantum(
          q_start,
          q_start,
          sample_dt,
          q_frames,
          commit_source_state: false,
          note: nil,
          runtime: runtime
        )
        q_frames.times do |offset|
          bus = quantum[offset]
          sample_idx = frame_index + offset
          ch_count.times { |channel_idx| rendered[channel_idx][sample_idx] = bus.channel(channel_idx) }
        end
        frame_index += q_frames
      end

      AudioBuffer.build_unchecked(rate, frames, rendered)
    end

    def has_path?(from_id : Int32, to_id : Int32) : Bool
      queue = Deque(Int32).new
      queue.push(from_id)
      seen = Array(Bool).new(@nodes.size, false)

      while !queue.empty?
        curr = queue.shift
        return true if curr == to_id
        next if curr < 0 || curr >= @nodes.size || seen[curr]

        seen[curr] = true
        enqueue_outgoing(curr, queue)
      end
      false
    end

    def cycle_contains_delay?(source_id : Int32, target_id : Int32) : Bool
      return true if delay_node?(source_id) || delay_node?(target_id)

      queue = Deque(Int32).new
      queue.push(target_id)
      seen = Array(Bool).new(@nodes.size, false)

      while !queue.empty?
        curr = queue.shift
        next if curr < 0 || curr >= @nodes.size || seen[curr]

        seen[curr] = true
        return true if delay_node?(curr)

        enqueue_outgoing(curr, queue)
      end
      false
    end

    def delay_node?(node_id : Int32) : Bool
      return false if node_id < 0 || node_id >= @nodes.size

      @nodes[node_id].is_a?(DelayNode)
    end

    def schedule_named_param_automation(automation : TimedAutomationEvent) : Nil
      return if automation.time_seconds < 0.0 || !automation.time_seconds.finite?

      target = AutomationTargets.parse(automation.target)
      return unless target

      matched = 0
      @nodes.each do |node|
        next unless target.matches_label?(node.label)

        param = node.param(target.param_name)
        next unless param

        should_apply = target.index.nil? || target.index == matched
        matched += 1
        next unless should_apply
        next unless param.event_time_valid_for_curves?(automation.time_seconds)

        apply_automation_event(param, automation)
      end
    end

    def validate_sequencer_automation_target(
      track_id : TrackId,
      automation : TimedAutomationEvent,
    ) : Nil
      if automation.time_seconds < 0.0 || !automation.time_seconds.finite?
        raise SequencerValidationError.new(
          SequencerValidationError::Kind::InvalidAutomationTime,
          track_id,
          automation.target,
          "invalid automation time #{automation.time_seconds} for target '#{automation.target}' on track '#{track_id.name}'"
        )
      end

      AutomationTargets.validate_shape!(track_id, automation)
      target = AutomationTargets.parse(automation.target)
      unless target
        raise SequencerValidationError.new(
          SequencerValidationError::Kind::InvalidAutomationTarget,
          track_id,
          automation.target,
          "invalid automation target '#{automation.target}' on track '#{track_id.name}'"
        )
      end

      matches = @nodes.count do |node|
        target.matches_label?(node.label) && !node.param(target.param_name).nil?
      end
      valid = if idx = target.index
                idx < matches
              else
                matches > 0
              end
      unless valid
        raise SequencerValidationError.new(
          SequencerValidationError::Kind::InvalidAutomationTarget,
          track_id,
          automation.target,
          "invalid automation target '#{automation.target}' on track '#{track_id.name}'"
        )
      end
    end

    private def apply_automation_event(param : AudioParam, automation : TimedAutomationEvent) : Nil
      param.time_domain = AudioParam::TimeDomain::Global
      case automation.shape
      when .set_value?
        return unless automation.value.finite?

        param.set_value_at_time(automation.value, automation.time_seconds)
      when .linear_ramp?
        return unless automation.value.finite?

        param.linear_ramp_to_value_at_time(automation.value, automation.time_seconds)
      when .value_curve?
        vals = automation.curve_values
        return if vals.nil? || vals.size < 2 || vals.any? { |v| !v.finite? }
        return if !automation.duration_seconds.finite? || automation.duration_seconds <= 0.0

        param.set_value_curve_at_time(vals, automation.time_seconds, automation.duration_seconds)
      end
    rescue GraphError
      # Ignore overlapping curve conflicts in infallible scheduling
    end

    private def enqueue_outgoing(node_id : Int32, queue : Deque(Int32)) : Nil
      @connections.each do |conn|
        queue.push(conn.destination_id) if conn.source_id == node_id
      end
      @param_connections.each do |conn|
        next if conn.source_id != node_id
        next if conn.destination.node_id == ParamId::LISTENER_NODE_ID

        queue.push(conn.destination.node_id)
      end
    end

    private def push_node(node : T) : T forall T
      @nodes << node
      node
    end

    private def validate_node_context!(node : AudioNode) : Nil
      unless node.context.same?(self)
        raise GraphError.new(GraphError::Kind::WrongContext)
      end
      if node.node_id < 0 || node.node_id >= @nodes.size
        raise GraphError.new(GraphError::Kind::UnknownNode)
      end
    end

    private def validate_param_target!(param : AudioParam) : Nil
      nid = param.owner_node_id
      return if nid == ParamId::LISTENER_NODE_ID

      if nid < 0 || nid >= @nodes.size
        raise GraphError.new(GraphError::Kind::UnknownParam)
      end
      unless @nodes[nid].param(param.param_key).same?(param)
        raise GraphError.new(GraphError::Kind::WrongContext)
      end
    end

    private def validate_output_index!(source : AudioNode, output : Int32) : Nil
      if output < 0 || output >= source.number_of_outputs
        raise GraphError.new(GraphError::Kind::InvalidConnectionIndex)
      end
    end

    private def validate_input_index!(destination : AudioNode, input : Int32) : Nil
      if input < 0 || input >= destination.number_of_inputs
        raise GraphError.new(GraphError::Kind::InvalidConnectionIndex)
      end
    end
  end

  # Deterministic offline WebAudio rendering context producing an `AudioBuffer`
  # or `Garnet::Audio::Sound`.
  class OfflineAudioContext
    getter number_of_channels : Int32
    getter length : Int32
    getter sample_rate : Int32
    getter current_time : Float64
    getter state : ContextState
    getter graph : AudioContext
    @suspend_frames : Array(Int32)

    def initialize(@number_of_channels : Int32, @length : Int32, @sample_rate : Int32)
      if @number_of_channels <= 0 || @number_of_channels > 32 ||
         @length <= 0 || !(3_000..384_000).includes?(@sample_rate)
        raise GraphError.new(GraphError::Kind::InvalidAudioBuffer)
      end
      @current_time = 0.0
      @state = ContextState::Suspended
      @suspend_frames = [] of Int32
      @graph = AudioContext.new(@sample_rate, @number_of_channels)
    end

    def render_quantum_size : Int32
      RENDER_QUANTUM_SIZE
    end

    def suspend(time : Float64) : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      raise GraphError.new(GraphError::Kind::NegativeTime) if time < 0.0
      raise GraphError.new(GraphError::Kind::InvalidAutomationValue) unless time.finite?

      frame = (time * @sample_rate.to_f64).floor.to_i
      if frame >= @length || @suspend_frames.includes?(frame)
        raise GraphError.new(GraphError::Kind::InvalidState)
      end
      @suspend_frames << frame
      @current_time = frame.to_f64 / @sample_rate.to_f64
      @state = ContextState::Suspended
    end

    def close : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      @state = ContextState::Closed
    end

    def start_rendering : AudioBuffer
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?

      @state = ContextState::Running
      buffer = @graph.render_offline_channels(@sample_rate, @length, @number_of_channels)
      @current_time = @length.to_f64 / @sample_rate.to_f64
      @state = ContextState::Closed
      buffer
    end

    def render_to_sound : Garnet::Audio::Sound
      start_rendering.to_sound
    end

    forward_missing_to @graph
  end
end
