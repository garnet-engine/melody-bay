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
    getter audio_worklet : AudioWorklet
    getter render_capacity : AudioRenderCapacity
    getter latency_hint : AudioContextLatencyCategory | Float64
    getter base_latency : Float64
    getter output_latency : Float64
    getter sink_id : AudioSinkId
    getter graph_version : UInt64 = 0_u64
    @origin_instant : Time::Instant
    @on_state_change : (ContextState -> Nil)? = nil
    @on_sink_change : (AudioSinkId -> Nil)? = nil

    def initialize(
      sample_rate : Int32 = 44_100,
      destination_channels : Int32 = 2,
      *,
      latency_hint : AudioContextLatencyCategory | Float64 = AudioContextLatencyCategory::Interactive,
      sink_id : AudioSinkId = AudioSinkType::Default,
      max_channel_count : Int32? = nil,
    )
      unless (3_000..384_000).includes?(sample_rate)
        raise GraphError.new(GraphError::Kind::InvalidAudioBuffer)
      end
      @sample_rate = sample_rate
      @current_time = 0.0
      @state = ContextState::Running
      @latency_hint = latency_hint
      @sink_id = sink_id
      @base_latency = compute_base_latency(sample_rate, latency_hint)
      @output_latency = @base_latency
      @origin_instant = Time.instant
      @audio_worklet = AudioWorklet.new
      @render_capacity = AudioRenderCapacity.new
      @listener = AudioListener.new
      @nodes = [] of AudioNode
      @connections = [] of NodeConnection
      @param_connections = [] of ParamConnection
      @listener.bind_context(self)
      @nodes << AudioDestinationNode.new(0, self, Math.max(destination_channels, 1), max_channel_count)
    end

    def self.new(options : AudioContextOptions) : self
      new(
        sample_rate: options.sample_rate || 44_100,
        destination_channels: options.channels,
        latency_hint: options.latency_hint,
        sink_id: options.sink_id
      )
    end

    def destination : AudioDestinationNode
      @nodes[0].as(AudioDestinationNode)
    end

    def render_quantum_size : Int32
      RENDER_QUANTUM_SIZE
    end

    def output_timestamp : AudioTimestamp
      perf = (Time.instant - @origin_instant).total_seconds
      ctx_t = Math.max(@current_time - @output_latency, 0.0)
      AudioTimestamp.new(ctx_t, perf)
    end

    def on_state_change(&block : ContextState -> Nil) : self
      @on_state_change = block
      self
    end

    def on_sink_change(&block : AudioSinkId -> Nil) : self
      @on_sink_change = block
      self
    end

    def sink_id=(sink : AudioSinkId) : AudioSinkId
      set_sink_id(sink)
      sink
    end

    # ameba:disable Naming/AccessorMethodName
    def set_sink_id(sink : AudioSinkId) : self
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?

      if sink != @sink_id
        @sink_id = sink
        @on_sink_change.try(&.call(sink))
      end
      self
    end

    def available_sinks(backend : Garnet::Audio::Backend = Garnet::Audio::Backend::System) : Array(Garnet::Audio::DeviceInfo)
      Garnet::Audio.playback_devices(backend)
    end

    def silent_sink? : Bool
      @sink_id == AudioSinkType::None
    end

    def suspend : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      transition_state!(ContextState::Suspended)
    end

    def resume : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      transition_state!(ContextState::Running)
    end

    def interrupt : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      transition_state!(ContextState::Interrupted)
    end

    def close : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      transition_state!(ContextState::Closed)
    end

    protected def set_current_time(time : Float64) : Nil
      @current_time = Math.max(time, 0.0)
    end

    protected def advance_time(delta_seconds : Float64) : Nil
      @current_time += delta_seconds if delta_seconds > 0.0
    end

    protected def update_output_latency(seconds : Float64) : Nil
      @output_latency = Math.max(seconds, @base_latency)
    end

    # Decodes any Kino-supported audio format (WAV, AIFF, CAF, FLAC, MP3,
    # Ogg Vorbis, Ogg Opus, AAC, MP4/M4A) into an `AudioBuffer` resampled to
    # this context's `sample_rate` (Crystal adaptation of `decodeAudioData`).
    def decode_audio_data(
      io : IO,
      *,
      channels : Int32 = 2,
      format : Kino::Audio::Format? = nil,
    ) : AudioBuffer
      pcm = Kino::Audio.decode(io, sample_rate: @sample_rate, channels: channels, format: format)
      AudioBuffer.from_interleaved_pcm(pcm.samples, pcm.sample_rate, pcm.channels)
    rescue ex : Kino::Audio::Error
      raise GraphError.new(GraphError::Kind::InvalidAudioBuffer, ex.message)
    end

    def decode_audio_data(
      bytes : Bytes,
      *,
      channels : Int32 = 2,
      format : Kino::Audio::Format? = nil,
    ) : AudioBuffer
      decode_audio_data(IO::Memory.new(bytes, writeable: false), channels: channels, format: format)
    end

    def decode_audio_data(
      path : Path | String,
      *,
      channels : Int32 = 2,
      format : Kino::Audio::Format? = nil,
    ) : AudioBuffer
      File.open(path.to_s, "rb") do |file|
        decode_audio_data(file, channels: channels, format: format)
      end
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

    # Creates a streaming decoded audio source from an `IO` or `Kino::Audio::Decoder`
    # (Crystal/Kino adaptation of `createMediaElementSource`).
    def create_stream_source(decoder : Kino::Audio::Decoder) : StreamAudioSourceNode
      push_node(StreamAudioSourceNode.new(@nodes.size, self, decoder))
    end

    def create_stream_source(
      io : IO,
      *,
      channels : Int32 = 2,
      format : Kino::Audio::Format? = nil,
    ) : StreamAudioSourceNode
      dec = Kino::Audio::Decoder.new(io, sample_rate: @sample_rate, channels: channels, format: format)
      create_stream_source(dec)
    end

    # Creates a live audio capture source backed by `Garnet::Audio::Capture`
    # (Crystal/Garnet adaptation of `createMediaStreamSource`).
    def create_capture_source(capture : Garnet::Audio::Capture) : CaptureAudioSourceNode
      push_node(CaptureAudioSourceNode.new(@nodes.size, self, capture))
    end

    # Creates a stream destination node capturing rendered audio quanta
    # (Crystal/Garnet/Kino adaptation of `createMediaStreamDestination`).
    def create_stream_destination(
      channels : Int32 = 2,
      *,
      max_queued_quanta : Int32 = 256,
      record_to_memory : Bool = true,
    ) : StreamAudioDestinationNode
      push_node(StreamAudioDestinationNode.new(@nodes.size, self, channels, max_queued_quanta, record_to_memory))
    end

    def create_audio_worklet_node(
      processor : AudioWorkletProcessor,
      options : AudioWorkletNodeOptions = AudioWorkletNodeOptions.new,
    ) : AudioWorkletNode
      push_node(AudioWorkletNode.new(@nodes.size, self, processor, options))
    end

    # Instantiates a registered processor from `audio_worklet` by name.
    def create_audio_worklet_node(
      name : String,
      options : AudioWorkletNodeOptions = AudioWorkletNodeOptions.new,
    ) : AudioWorkletNode
      processor = @audio_worklet.instantiate(name, options)
      create_audio_worklet_node(processor, options)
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
      unless @connections.includes?(conn)
        @connections << conn
        @graph_version &+= 1
      end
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
      unless @param_connections.includes?(conn)
        @param_connections << conn
        @graph_version &+= 1
      end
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
      @graph_version &+= 1
    end

    def disconnect(source : AudioNode, destination : AudioParam, output : Int32 = 0) : Nil
      validate_node_context!(source)
      validate_output_index!(source, output)
      validate_param_target!(destination)

      target = ParamConnection.new(source.node_id, output, destination.id)
      @param_connections.reject! { |conn| conn == target }
      @graph_version &+= 1
    end

    def disconnect_outputs(source : AudioNode) : Nil
      validate_node_context!(source)
      @connections.reject! { |conn| conn.source_id == source.node_id }
      @graph_version &+= 1
    end

    def disconnect_param_outputs(source : AudioNode) : Nil
      validate_node_context!(source)
      @param_connections.reject! { |conn| conn.source_id == source.node_id }
      @graph_version &+= 1
    end

    def disconnect_output_index(source : AudioNode, output : Int32) : Nil
      validate_node_context!(source)
      validate_output_index!(source, output)
      @connections.reject! { |conn| conn.source_id == source.node_id && conn.output == output }
      @param_connections.reject! { |conn| conn.source_id == source.node_id && conn.output == output }
      @graph_version &+= 1
    end

    def disconnect_all_to(source : AudioNode, destination : AudioNode) : Nil
      validate_node_context!(source)
      validate_node_context!(destination)
      @connections.reject! { |conn| conn.source_id == source.node_id && conn.destination_id == destination.node_id }
      @graph_version &+= 1
    end

    def disconnect_output_to(source : AudioNode, destination : AudioNode, output : Int32) : Nil
      validate_node_context!(source)
      validate_node_context!(destination)
      validate_output_index!(source, output)
      @connections.reject! do |conn|
        conn.source_id == source.node_id && conn.destination_id == destination.node_id && conn.output == output
      end
      @graph_version &+= 1
    end

    def disconnect_all_to_param(source : AudioNode, destination : AudioParam) : Nil
      validate_node_context!(source)
      validate_param_target!(destination)
      pid = destination.id
      @param_connections.reject! { |conn| conn.source_id == source.node_id && conn.destination == pid }
      @graph_version &+= 1
    end

    def renderer(sample_rate : Int32 = @sample_rate) : GraphAudioRenderer
      GraphAudioRenderer.new(self, sample_rate)
    end

    # Attaches this live `AudioContext` directly to a `Garnet::Audio::Mixer` via
    # `GarnetSoundSource`, keeping playback state, time, and live graph mutations
    # synchronized automatically.
    def connect_to(
      mixer : Garnet::Audio::Mixer,
      *,
      bus : Garnet::Audio::Bus? = nil,
      gain : Float32 = 1.0_f32,
    ) : Garnet::Audio::Voice
      update_output_latency(RENDER_QUANTUM_SIZE.to_f64 / mixer.sample_rate.to_f64)
      source = GarnetSoundSource.new(renderer(mixer.sample_rate))
      mixer.play_source(source, bus: bus, gain: gain)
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

    private def transition_state!(new_state : ContextState) : Nil
      return if @state == new_state

      @state = new_state
      @on_state_change.try(&.call(new_state))
    end

    private def compute_base_latency(
      sample_rate : Int32,
      hint : AudioContextLatencyCategory | Float64,
    ) : Float64
      quantum_s = RENDER_QUANTUM_SIZE.to_f64 / sample_rate.to_f64
      case hint
      when Float64
        Math.max(hint, quantum_s)
      when AudioContextLatencyCategory::Interactive
        quantum_s * 2.0
      when AudioContextLatencyCategory::Balanced
        quantum_s * 4.0
      when AudioContextLatencyCategory::Playback
        quantum_s * 8.0
      else
        quantum_s * 2.0
      end
    end

    private def push_node(node : T) : T forall T
      @nodes << node
      @graph_version &+= 1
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
  # or `Garnet::Audio::Sound`, with real mid-render `suspend` / `resume` support.
  class OfflineAudioContext
    getter number_of_channels : Int32
    getter length : Int32
    getter sample_rate : Int32
    getter current_time : Float64
    getter state : ContextState
    getter graph : AudioContext
    @suspend_callbacks : Hash(Int32, Proc(OfflineAudioContext, Nil))
    @suspend_channels : Hash(Int32, Channel(Nil))
    @resume_channel : Channel(Nil)? = nil
    @on_complete : (AudioBuffer -> Nil)? = nil
    @on_state_change : (ContextState -> Nil)? = nil

    def initialize(@number_of_channels : Int32, @length : Int32, @sample_rate : Int32)
      if @number_of_channels <= 0 || @number_of_channels > 32 ||
         @length <= 0 || !(3_000..384_000).includes?(@sample_rate)
        raise GraphError.new(GraphError::Kind::InvalidAudioBuffer)
      end
      @current_time = 0.0
      @state = ContextState::Suspended
      @suspend_callbacks = {} of Int32 => (OfflineAudioContext -> Nil)
      @suspend_channels = {} of Int32 => Channel(Nil)
      @graph = AudioContext.new(@sample_rate, @number_of_channels)
    end

    def render_quantum_size : Int32
      RENDER_QUANTUM_SIZE
    end

    def on_complete(&block : AudioBuffer -> Nil) : self
      @on_complete = block
      self
    end

    def on_state_change(&block : ContextState -> Nil) : self
      @on_state_change = block
      self
    end

    # Schedules a synchronous mid-render suspension at the render quantum
    # containing `time`. When offline rendering reaches that quantum, the block
    # runs with `current_time` updated so callers can inspect nodes, modify
    # parameters, or rewire the graph before rendering continues.
    def suspend(time : Float64, &block : OfflineAudioContext -> Nil) : self
      q_frame = validate_and_quantize_suspend_time!(time)
      @suspend_callbacks[q_frame] = block
      self
    end

    # Schedules a fiber-suspending pause at the render quantum containing `time`.
    # Returns a `Channel(Nil)` that receives a signal once paused; call `#resume`
    # from another fiber to continue rendering.
    def suspend(time : Float64) : Channel(Nil)
      q_frame = validate_and_quantize_suspend_time!(time)
      ch = Channel(Nil).new(1)
      @suspend_channels[q_frame] = ch
      ch
    end

    # Resumes offline rendering after a channel-based `#suspend(time)` pause.
    def resume : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?

      if ch = @resume_channel
        @resume_channel = nil
        ch.send(nil)
      end
    end

    def close : Nil
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      transition_state!(ContextState::Closed)
    end

    def start_rendering : AudioBuffer
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?

      transition_state!(ContextState::Running)
      compiled = @graph.compile
      compiled.destination_channels = @number_of_channels
      runtime = compiled.create_runtime
      version = @graph.graph_version

      sample_dt = 1.0 / @sample_rate.to_f64
      channels = Array(Slice(Float32)).new(@number_of_channels) { Slice(Float32).new(@length, 0.0_f32) }
      frame_offset = 0

      while frame_offset < @length
        compiled, runtime, version = handle_suspend_point!(frame_offset, compiled, runtime, version)
        q_frames = Math.min(@length - frame_offset, RENDER_QUANTUM_SIZE)
        q_start = frame_offset.to_f64 * sample_dt
        @current_time = q_start
        @graph.set_current_time(q_start)

        buses = compiled.render_bus_quantum(q_start, q_start, sample_dt, q_frames, true, nil, runtime)
        q_frames.times do |i|
          bus = buses[i]
          @number_of_channels.times { |channel_idx| channels[channel_idx][frame_offset + i] = bus.channel_or_zero(channel_idx) }
        end

        frame_offset += q_frames
      end

      final_time = @length.to_f64 * sample_dt
      @current_time = final_time
      @graph.set_current_time(final_time)
      transition_state!(ContextState::Closed)

      buffer = AudioBuffer.build_unchecked(@sample_rate, @length, channels)
      @on_complete.try(&.call(buffer))
      buffer
    end

    def render_to_sound : Garnet::Audio::Sound
      start_rendering.to_sound
    end

    forward_missing_to @graph

    private def transition_state!(new_state : ContextState) : Nil
      return if @state == new_state

      @state = new_state
      @on_state_change.try(&.call(new_state))
    end

    private def validate_and_quantize_suspend_time!(time : Float64) : Int32
      raise GraphError.new(GraphError::Kind::ContextClosed) if @state.closed?
      raise GraphError.new(GraphError::Kind::NegativeTime) if time < 0.0
      raise GraphError.new(GraphError::Kind::InvalidAutomationValue) unless time.finite?

      raw_frame = (time * @sample_rate.to_f64).floor.to_i
      q_frame = (raw_frame // RENDER_QUANTUM_SIZE) * RENDER_QUANTUM_SIZE
      if q_frame >= @length || @suspend_callbacks.has_key?(q_frame) || @suspend_channels.has_key?(q_frame)
        raise GraphError.new(GraphError::Kind::InvalidState)
      end
      q_frame
    end

    private def handle_suspend_point!(
      frame_offset : Int32,
      compiled : CompiledGraph,
      runtime : GraphRuntime,
      version : UInt64,
    ) : Tuple(CompiledGraph, GraphRuntime, UInt64)
      cb = @suspend_callbacks.delete(frame_offset)
      wait_ch = @suspend_channels.delete(frame_offset)
      return {compiled, runtime, version} unless cb || wait_ch

      t = frame_offset.to_f64 / @sample_rate.to_f64
      @current_time = t
      @graph.set_current_time(t)
      transition_state!(ContextState::Suspended)

      if cb
        cb.call(self)
      elsif wait_ch
        resume_ch = Channel(Nil).new(1)
        @resume_channel = resume_ch
        wait_ch.send(nil)
        resume_ch.receive
      end

      transition_state!(ContextState::Running)

      if @graph.graph_version != version
        new_compiled = @graph.compile
        new_compiled.destination_channels = @number_of_channels
        runtime.resize_for(@graph.nodes.size)
        return {new_compiled, runtime, @graph.graph_version}
      end
      {compiled, runtime, version}
    end
  end
end
