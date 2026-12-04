module MelodyBay
  # Runtime note event passed into a compiled graph when rendering a sequencer voice.
  struct NoteEvent
    getter start_seconds : Float64
    getter duration_seconds : Float64
    getter frequency : Float32
    getter base_frequency : Float32
    getter velocity : Float32

    def initialize(
      @start_seconds : Float64,
      @duration_seconds : Float64,
      @frequency : Float32,
      @base_frequency : Float32,
      @velocity : Float32,
    )
    end

    def active_at?(time : Float64) : Bool
      time >= @start_seconds && time < @start_seconds + @duration_seconds
    end

    def gate_gain(local_time : Float64) : Float32
      release_seconds = 0.018
      return 0.0_f32 if @duration_seconds <= Float64::EPSILON

      remaining = @duration_seconds - local_time
      release = Math.min(release_seconds, @duration_seconds * 0.5)
      return 1.0_f32 if release <= Float64::EPSILON || remaining >= release

      x = (remaining / release).clamp(0.0, 1.0).to_f32
      x * x * (3.0_f32 - 2.0_f32 * x)
    end

    def pitch_ratio : Float32
      if @base_frequency.finite? && @base_frequency > 0.0_f32
        @frequency / @base_frequency
      else
        1.0_f32
      end
    end
  end

  # Fast-path descriptor for standard 5-node sample instruments.
  struct CompiledSampleVoice
    getter source_id : Int32
    getter envelope_gain_id : Int32
    getter channel_gain_id : Int32
    getter pan_id : Int32

    def initialize(@source_id : Int32, @envelope_gain_id : Int32, @channel_gain_id : Int32, @pan_id : Int32)
    end
  end

  # Per-node mutable DSP state allocated per rendering instance / voice.
  class NodeRuntime
    property phase : Float64 = 0.0
    property source_time : Float64? = nil
    property delay_buffer : Array(AudioBus) = [] of AudioBus
    property delay_write_index : Int32 = 0
    property delay_channels : Int32 = 0
    property delay_written_indices : Array(Int32) = [] of Int32
    property biquad_state : DSP::BiquadState = DSP::BiquadState.new
    property iir_x_history : Array(AudioBus) = [] of AudioBus
    property iir_y_history : Array(AudioBus) = [] of AudioBus
    property convolver : DSP::PartitionedConvolver = DSP::PartitionedConvolver.new
    property waveshaper : DSP::WaveShaperState = DSP::WaveShaperState.new
    property compressor_state : DSP::CompressorState = DSP::CompressorState.new
    property hrtf_state : DSP::HrtfPannerState = DSP::HrtfPannerState.new
  end

  # Graph-wide runtime state holding per-node states and previous-quantum outputs.
  class GraphRuntime
    getter node_states : Array(NodeRuntime)
    property previous_quantum_outputs : Array(Array(AudioBus)) = [] of Array(AudioBus)
    property rendered_frames : Int64 = 0_i64

    def initialize(node_count : Int32)
      @node_states = Array(NodeRuntime).new(node_count) { NodeRuntime.new }
    end

    # Preserves existing node DSP states when the live graph grows.
    def resize_for(node_count : Int32) : Nil
      while @node_states.size < node_count
        @node_states << NodeRuntime.new
      end
    end
  end

  # Sample voice cached param runtimes for fast tracker/sampler playback.
  class SampleVoiceRuntime
    property source_time : Float64? = nil
    getter playback_rate : ParamTimelineRuntime = ParamTimelineRuntime.new
    getter detune : ParamTimelineRuntime = ParamTimelineRuntime.new
    getter envelope_gain : ParamTimelineRuntime = ParamTimelineRuntime.new
    getter channel_gain : ParamTimelineRuntime = ParamTimelineRuntime.new
    getter pan : ParamTimelineRuntime = ParamTimelineRuntime.new
  end

  # Per-voice runtime container for sequencer playback.
  class VoiceRuntime
    property graph_runtime : GraphRuntime? = nil
    getter sample_voice : SampleVoiceRuntime = SampleVoiceRuntime.new
  end

  # Topologically compiled, quantum-based executable WebAudio audio graph.
  class CompiledGraph
    getter nodes : Array(AudioNode)
    getter connections : Array(NodeConnection)
    getter inbound_connections : Array(Array(NodeConnection))
    getter param_connections : Array(ParamConnection)
    getter delay_cycle_nodes : Array(Bool)
    getter order : Array(Int32)
    getter order_index : Array(Int32)
    getter sample_voice : CompiledSampleVoice?
    getter listener : AudioListener
    getter sample_rate : Int32
    property destination_channels : Int32

    def initialize(
      @nodes : Array(AudioNode),
      @connections : Array(NodeConnection),
      @inbound_connections : Array(Array(NodeConnection)),
      @param_connections : Array(ParamConnection),
      @delay_cycle_nodes : Array(Bool),
      @order : Array(Int32),
      @order_index : Array(Int32),
      @sample_voice : CompiledSampleVoice?,
      @listener : AudioListener,
      @sample_rate : Int32,
      @destination_channels : Int32,
    )
    end

    def self.compile(context : AudioContext) : self
      node_count = context.nodes.size
      indegree = Array(Int32).new(node_count, 0)

      context.connections.each do |conn|
        next if context.delay_node?(conn.destination_id)

        indegree[conn.destination_id] += 1
      end
      context.param_connections.each do |conn|
        target = conn.destination.node_id
        next if target == ParamId::LISTENER_NODE_ID || context.delay_node?(target)

        indegree[target] += 1
      end

      order = topological_sort(context, indegree)
      raise GraphError.new(GraphError::Kind::Cycle) if order.size != node_count

      order_index = Array(Int32).new(node_count, 0)
      order.each_with_index { |nid, idx| order_index[nid] = idx }

      inbound = Array(Array(NodeConnection)).new(node_count) { [] of NodeConnection }
      context.connections.each { |conn| inbound[conn.destination_id] << conn }

      delay_cycles = detect_delay_cycles(context)
      sample_voice = detect_sample_voice(context)

      new(
        context.nodes.dup,
        context.connections.dup,
        inbound,
        context.param_connections.dup,
        delay_cycles,
        order,
        order_index,
        sample_voice,
        context.listener,
        context.sample_rate,
        context.destination.channel_count
      )
    end

    def create_runtime : GraphRuntime
      GraphRuntime.new(@nodes.size)
    end

    # Renders a full render quantum (up to 128 frames) node-by-node in
    # topological order per W3C WebAudio's block-processing model.
    def render_bus_quantum(
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      frames : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
    ) : Array(AudioBus)
      count = Math.min(frames, RENDER_QUANTUM_SIZE)
      return [] of AudioBus if count <= 0

      runtime.resize_for(@nodes.size)
      node_outputs = Array(Array(AudioBus)).new(@nodes.size) { [] of AudioBus }

      @order.each do |nid|
        node = @nodes[nid]
        inputs = mix_node_inputs_quantum(nid, node, count, node_outputs)
        node_outputs[nid] = evaluate_node_quantum(
          node, inputs, start_time, global_start, sample_dt, count,
          commit_source_state, note, runtime, node_outputs
        )
      end

      commit_delay_feedback_quantum!(runtime, count, node_outputs)
      runtime.previous_quantum_outputs = node_outputs
      runtime.rendered_frames += count

      dest_channels = @nodes[0].as(AudioDestinationNode).channel_count
      dest_channels = @destination_channels if @destination_channels > 0 && @destination_channels != dest_channels
      dest_cfg = ChannelConfig.new(dest_channels, ChannelCountMode::Explicit, ChannelInterpretation::Speakers)
      dest_block = node_outputs[0]
      Array(AudioBus).new(count) { |frame| dest_block[frame].apply_channel_config(dest_cfg) }
    end

    def render_frame_quantum(
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      frames : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
    ) : Array(StereoFrame)
      buses = render_bus_quantum(start_time, global_start, sample_dt, frames, commit_source_state, note, runtime)
      buses.map(&.to_frame)
    end

    def render_note_quantum(
      note : NoteEvent,
      sequence_quantum_start : Float64,
      sample_dt : Float64,
      frames : Int32,
      voice_runtime : VoiceRuntime,
    ) : Array(StereoFrame)
      count = Math.min(frames, RENDER_QUANTUM_SIZE)
      rendered = if sv = @sample_voice
                   Array(StereoFrame).new(count) do |frame|
                     seq_t = sequence_quantum_start + frame.to_f64 * sample_dt
                     local_t = seq_t - note.start_seconds
                     render_sample_voice(sv, note, local_t, seq_t, sample_dt, voice_runtime.sample_voice)
                   end
                 else
                   gr = voice_runtime.graph_runtime || create_runtime
                   voice_runtime.graph_runtime = gr
                   local_start = sequence_quantum_start - note.start_seconds
                   render_frame_quantum(local_start, sequence_quantum_start, sample_dt, count, true, note, gr)
                 end

      count.times do |i|
        seq_t = sequence_quantum_start + i.to_f64 * sample_dt
        local_t = seq_t - note.start_seconds
        rendered[i] = rendered[i] * (note.velocity * note.gate_gain(local_t))
      end

      rendered
    end

    # W3C WebAudio §1.10 channel mixing across all connected inputs of `node`.
    private def mix_node_inputs_quantum(
      nid : Int32,
      node : AudioNode,
      count : Int32,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      inbound = @inbound_connections[nid]
      return Array(AudioBus).new(count, AudioBus.silent(1)) if inbound.empty?

      is_delay = node.is_a?(DelayNode)
      target_order = @order_index[nid]
      active_conns = inbound.reject { |conn| is_delay && @order_index[conn.source_id] >= target_order }
      return Array(AudioBus).new(count, AudioBus.silent(1)) if active_conns.empty?

      cfg = node.channel_config
      Array(AudioBus).new(count) do |frame|
        mix_connections_at_frame(active_conns, cfg, frame, node_outputs)
      end
    end

    private def mix_connections_at_frame(
      conns : Array(NodeConnection),
      cfg : ChannelConfig,
      frame : Int32,
      node_outputs : Array(Array(AudioBus)),
    ) : AudioBus
      max_in_ch = 1
      buses = Array(AudioBus).new(conns.size) do |idx|
        conn = conns[idx]
        b = output_bus_at(conn.source_id, conn.output, frame, node_outputs)
        max_in_ch = b.channel_count if b.channel_count > max_in_ch
        b
      end

      computed_ch = computed_channel_count(cfg, max_in_ch)
      mixed = buses[0].mix_to_channels(computed_ch, cfg.channel_interpretation)
      (1...buses.size).each do |i|
        mixed = mixed + buses[i].mix_to_channels(computed_ch, cfg.channel_interpretation)
      end
      mixed
    end

    private def computed_channel_count(cfg : ChannelConfig, max_in_ch : Int32) : Int32
      case cfg.channel_count_mode
      when .explicit?
        Math.max(cfg.channel_count, 1)
      when .clamped_max?
        Math.max(Math.min(max_in_ch, Math.max(cfg.channel_count, 1)), 1)
      else
        Math.max(max_in_ch, 1)
      end
    end

    private def commit_delay_feedback_quantum!(
      runtime : GraphRuntime,
      count : Int32,
      node_outputs : Array(Array(AudioBus)),
    ) : Nil
      @nodes.each_with_index do |node, nid|
        next unless node.is_a?(DelayNode) && @delay_cycle_nodes[nid]

        state = runtime.node_states[nid]
        buf = state.delay_buffer
        next if buf.empty? || state.delay_written_indices.size < count

        target_order = @order_index[nid]
        fb_conns = @inbound_connections[nid].select { |conn| @order_index[conn.source_id] >= target_order }
        next if fb_conns.empty?

        cfg = node.channel_config
        count.times do |frame|
          slot = state.delay_written_indices[frame]
          fb_bus = mix_connections_at_frame(fb_conns, cfg, frame, node_outputs)
          buf[slot] = buf[slot] + fb_bus
        end
      end
    end

    private def output_bus_at(
      source_id : Int32,
      output_idx : Int32,
      frame : Int32,
      node_outputs : Array(Array(AudioBus)),
    ) : AudioBus
      block = node_outputs[source_id]
      return AudioBus.silent(1) if frame >= block.size

      extract_output_port(@nodes[source_id], output_idx, block[frame])
    end

    private def extract_output_port(src : AudioNode, output_idx : Int32, bus : AudioBus) : AudioBus
      case src
      when ChannelSplitterNode
        output_idx < src.output_count ? AudioBus.mono(bus.channel_or_zero(output_idx)) : AudioBus.silent(1)
      when AudioWorkletNode
        worklet_output_bus(src, output_idx, bus)
      else
        bus
      end
    end

    private def worklet_output_bus(node : AudioWorkletNode, output_idx : Int32, bus : AudioBus) : AudioBus
      if counts = node.output_channel_count
        return AudioBus.silent(1) if output_idx >= counts.size

        start_ch = 0
        output_idx.times { |i| start_ch += counts[i] }
        ch_count = Math.max(counts[output_idx], 1)
        arr = Array(Float32).new(ch_count) { |i| bus.channel_or_zero(start_ch + i) }
        AudioBus.from_channels(arr)
      else
        output_idx < node.output_count ? bus : AudioBus.silent(1)
      end
    end

    private def evaluate_node_quantum(
      node : AudioNode,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      state = runtime.node_states[node.node_id]
      if src = eval_source_quantum(
           node, state, start_time, global_start, sample_dt, count,
           commit_source_state, note, runtime, node_outputs
         )
        return src
      end
      if fx = eval_effect_quantum(
           node, state, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs
         )
        return fx
      end
      eval_routing_quantum(
        node, state, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs
      )
    end

    private def eval_source_quantum(
      node : AudioNode,
      state : NodeRuntime,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)?
      case node
      when ConstantSourceNode
        eval_constant_quantum(node, start_time, global_start, sample_dt, count, commit_source_state, note, runtime, node_outputs)
      when OscillatorNode
        eval_oscillator_quantum(node, state, start_time, global_start, sample_dt, count, commit_source_state, note, runtime, node_outputs)
      when AudioBufferSourceNode
        eval_buffer_source_quantum(node, state, start_time, global_start, sample_dt, count, commit_source_state, note, runtime, node_outputs)
      when SoundDataSourceNode
        eval_sound_data_quantum(node, state, start_time, sample_dt, count, commit_source_state)
      when StreamAudioSourceNode
        node.read_quantum(count)
      when CaptureAudioSourceNode
        node.read_quantum(count)
      end
    end

    private def eval_effect_quantum(
      node : AudioNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)?
      case node
      when GainNode
        Array(AudioBus).new(count) do |frame|
          g = eval_param_frame(node.gain, frame, start_time, global_start, sample_dt, runtime, node_outputs)
          inputs[frame].scaled(g)
        end
      when StereoPannerNode
        Array(AudioBus).new(count) do |frame|
          pan = eval_param_frame(node.pan, frame, start_time, global_start, sample_dt, runtime, node_outputs).clamp(-1.0_f32, 1.0_f32)
          DSP.stereo_panner_bus(inputs[frame], pan)
        end
      when BiquadFilterNode
        eval_biquad_quantum(node, state, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs)
      when IIRFilterNode
        Array(AudioBus).new(count) do |frame|
          DSP.process_iir(inputs[frame], node.feedforward, node.feedback, state.iir_x_history, state.iir_y_history)
        end
      when DelayNode
        eval_delay_quantum(node, state, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs)
      when WaveShaperNode
        eval_waveshaper_quantum(node, state, inputs, count)
      when DynamicsCompressorNode
        eval_compressor_quantum(node, state, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs)
      when ConvolverNode
        eval_convolver_quantum(node, state, inputs, count)
      end
    end

    private def eval_routing_quantum(
      node : AudioNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      case node
      when AudioDestinationNode
        inputs
      when StreamAudioDestinationNode
        node.push_quantum(inputs)
        inputs
      when AnalyserNode
        inputs.each { |bus| node.state.push_bus(bus) }
        inputs
      when PannerNode
        eval_panner_quantum(node, state, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs)
      when ChannelSplitterNode
        node.output_count > 0 ? inputs : Array(AudioBus).new(count, AudioBus.silent(1))
      when ChannelMergerNode
        eval_channel_merger_quantum(node, count, node_outputs)
      when AudioWorkletNode
        eval_worklet_quantum(node, inputs, start_time, global_start, sample_dt, count, runtime, node_outputs)
      else
        inputs
      end
    end

    private def eval_constant_quantum(
      node : ConstantSourceNode,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      scheduled = node.start_scheduled? || !note.nil?
      start_t = node.start_scheduled? ? node.start_time : 0.0

      Array(AudioBus).new(count) do |frame|
        next AudioBus.silent(1) if node.ended? || !scheduled

        t = start_time + frame.to_f64 * sample_dt
        if source_ended?(t, node.stop_time)
          node.ended = true if commit_source_state
          next AudioBus.silent(1)
        end
        next AudioBus.silent(1) unless source_active?(t, start_t, node.stop_time)

        AudioBus.mono(eval_param_frame(node.offset, frame, start_time, global_start, sample_dt, runtime, node_outputs))
      end
    end

    private def eval_oscillator_quantum(
      node : OscillatorNode,
      state : NodeRuntime,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      scheduled = node.start_scheduled? || !note.nil?
      start_t = node.start_scheduled? ? node.start_time : 0.0
      sr = sample_dt > 0.0 ? (1.0 / sample_dt) : @sample_rate.to_f64

      Array(AudioBus).new(count) do |frame|
        next AudioBus.silent(1) if node.ended? || !scheduled

        t = start_time + frame.to_f64 * sample_dt
        if source_ended?(t, node.stop_time)
          node.ended = true if commit_source_state
          next AudioBus.silent(1)
        end
        next AudioBus.silent(1) unless source_active?(t, start_t, node.stop_time)

        freq = eval_param_frame(node.frequency, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        if n = note
          freq *= n.pitch_ratio unless source_drives_param?(node.node_id)
        end
        detune = eval_param_frame(node.detune, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        freq *= 2.0_f32 ** (detune / 1200.0_f32)

        sample = node.waveform.sample_band_limited(state.phase.to_f32, freq, sr)
        if freq.finite?
          # Supports negative frequencies per W3C §1.27 (reversing phase)
          next_phase = state.phase + freq.to_f64 * sample_dt
          state.phase = next_phase - next_phase.floor
        end
        AudioBus.mono(sample)
      end
    end

    private def eval_buffer_source_quantum(
      node : AudioBufferSourceNode,
      state : NodeRuntime,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      buffer = node.render_buffer
      return Array(AudioBus).new(count, AudioBus.silent(1)) unless buffer

      start_t = node.start_scheduled? ? node.start_time : 0.0
      Array(AudioBus).new(count) do |frame|
        t = start_time + frame.to_f64 * sample_dt
        next AudioBus.silent(buffer.number_of_channels) unless buffer_source_active?(node, t, commit_source_state, note)

        rate = effective_buffer_rate(node, frame, start_time, global_start, sample_dt, note, runtime, node_outputs)
        next AudioBus.silent(buffer.number_of_channels) unless rate.finite?

        src_time = state.source_time || (node.offset + Math.max(t - start_t, 0.0) * rate.to_f64)
        state.source_time = src_time

        if buffer_source_finished?(node, buffer, src_time)
          node.ended = true if note.nil? && commit_source_state
          next AudioBus.silent(buffer.number_of_channels)
        end

        bus = sample_buffer_at(buffer, src_time, node.loop?, node.loop_range, rate, sample_dt)
        state.source_time = src_time + sample_dt * rate.to_f64
        bus
      end
    end

    private def eval_sound_data_quantum(
      node : SoundDataSourceNode,
      state : NodeRuntime,
      start_time : Float64,
      sample_dt : Float64,
      count : Int32,
      commit_source_state : Bool,
    ) : Array(AudioBus)
      Array(AudioBus).new(count) do |frame|
        next AudioBus.silent(1) if node.ended? || !node.start_scheduled?

        t = start_time + frame.to_f64 * sample_dt
        if source_ended?(t, node.stop_time)
          node.ended = true if commit_source_state
          next AudioBus.silent(1)
        end
        next AudioBus.silent(1) unless source_active?(t, node.start_time, node.stop_time)

        src_time = state.source_time || Math.max(t - node.start_time, 0.0)
        if src_time >= node.buffer.duration
          node.ended = true if commit_source_state
          next AudioBus.silent(1)
        end
        bus = node.buffer.bus_at(src_time)
        state.source_time = src_time + sample_dt
        bus
      end
    end

    private def eval_biquad_quantum(
      node : BiquadFilterNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      sr = sample_dt > 0.0 ? (1.0 / sample_dt) : @sample_rate.to_f64
      Array(AudioBus).new(count) do |frame|
        freq = eval_param_frame(node.frequency, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        detune = eval_param_frame(node.detune, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        q = eval_param_frame(node.q, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        gain = eval_param_frame(node.gain, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        eff_freq = freq * (2.0_f32 ** (detune / 1200.0_f32))
        coeffs = DSP::BiquadCoefficients.compute(node.filter_type, eff_freq, q, gain, sr)
        state.biquad_state.process(inputs[frame], coeffs)
      end
    end

    private def eval_delay_quantum(
      node : DelayNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      in_ch = inputs.first?.try(&.channel_count) || 1
      # Preallocate once for max_delay_time so modulating delay_time never wipes the buffer!
      max_samples = (node.max_delay_time / Math.max(sample_dt, 1.0e-9)).ceil.to_i
      buf_len = Math.max(max_samples, RENDER_QUANTUM_SIZE) + RENDER_QUANTUM_SIZE + 2
      ensure_delay_buffer!(state, buf_len, in_ch)

      state.delay_written_indices.clear
      in_cycle = @delay_cycle_nodes[node.node_id]

      Array(AudioBus).new(count) do |frame|
        delay_s = eval_param_frame(node.delay_time, frame, start_time, global_start, sample_dt, runtime, node_outputs).to_f64
        delay_s = delay_s.clamp(0.0, node.max_delay_time)
        delay_samples = Math.max(delay_s / sample_dt, 0.0)
        delay_samples = Math.max(delay_samples, RENDER_QUANTUM_SIZE.to_f64) if in_cycle

        write_slot = state.delay_write_index
        state.delay_written_indices << write_slot
        delayed = DSP.process_delay_sample(state.delay_buffer, write_slot, inputs[frame], delay_samples)
        state.delay_write_index = (write_slot + 1) % state.delay_buffer.size
        delayed
      end
    end

    private def ensure_delay_buffer!(state : NodeRuntime, buf_len : Int32, channels : Int32) : Nil
      if state.delay_buffer.empty? || state.delay_buffer.size < buf_len
        state.delay_buffer = Array(AudioBus).new(buf_len, AudioBus.silent(channels))
        state.delay_write_index = 0
        state.delay_channels = channels
      elsif state.delay_channels != channels
        state.delay_buffer.map!(&.mix_speaker_layout(channels))
        state.delay_channels = channels
      end
    end

    private def eval_waveshaper_quantum(
      node : WaveShaperNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      count : Int32,
    ) : Array(AudioBus)
      if curve = node.curve
        Array(AudioBus).new(count) { |frame| state.waveshaper.process(inputs[frame], curve, node.oversample) }
      else
        inputs.each { |bus| state.waveshaper.record_bypass(bus) }
        inputs
      end
    end

    private def eval_compressor_quantum(
      node : DynamicsCompressorNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      Array(AudioBus).new(count) do |frame|
        params = DSP::CompressorParams.new(
          eval_param_frame(node.threshold, frame, start_time, global_start, sample_dt, runtime, node_outputs),
          eval_param_frame(node.knee, frame, start_time, global_start, sample_dt, runtime, node_outputs),
          eval_param_frame(node.ratio, frame, start_time, global_start, sample_dt, runtime, node_outputs),
          eval_param_frame(node.attack, frame, start_time, global_start, sample_dt, runtime, node_outputs),
          eval_param_frame(node.release, frame, start_time, global_start, sample_dt, runtime, node_outputs),
          sample_dt
        )
        compressed, reduction_db = state.compressor_state.process(inputs[frame], params)
        node.reduction = reduction_db
        compressed
      end
    end

    private def eval_convolver_quantum(
      node : ConvolverNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      count : Int32,
    ) : Array(AudioBus)
      if buf = node.buffer
        state.convolver.process_block(inputs, buf, node.buffer_normalize?)
      else
        Array(AudioBus).new(count, AudioBus.silent(1))
      end
    end

    private def eval_panner_quantum(
      node : PannerNode,
      state : NodeRuntime,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      sr = sample_dt > 0.0 ? (1.0 / sample_dt) : @sample_rate.to_f64
      Array(AudioBus).new(count) do |frame|
        spatial = build_panner_spatial_params(node, frame, start_time, global_start, sample_dt, runtime, node_outputs)
        if node.panning_model.hrtf?
          state.hrtf_state.process(inputs[frame], spatial, sr)
        else
          DSP.pan_position(inputs[frame], spatial)
        end
      end
    end

    private def build_panner_spatial_params(
      node : PannerNode,
      frame : Int32,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : DSP::PannerSpatialParams
      px = eval_param_frame(node.position_x, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      py = eval_param_frame(node.position_y, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      pz = eval_param_frame(node.position_z, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      ox = eval_param_frame(node.orientation_x, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      oy = eval_param_frame(node.orientation_y, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      oz = eval_param_frame(node.orientation_z, frame, start_time, global_start, sample_dt, runtime, node_outputs)

      # Evaluate AudioListener params through eval_param_frame so AudioNode->AudioListener modulation works!
      lx = eval_param_frame(@listener.position_x, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      ly = eval_param_frame(@listener.position_y, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      lz = eval_param_frame(@listener.position_z, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      lfx = eval_param_frame(@listener.forward_x, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      lfy = eval_param_frame(@listener.forward_y, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      lfz = eval_param_frame(@listener.forward_z, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      lux = eval_param_frame(@listener.up_x, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      luy = eval_param_frame(@listener.up_y, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      luz = eval_param_frame(@listener.up_z, frame, start_time, global_start, sample_dt, runtime, node_outputs)

      l_fwd = DSP::Vec3.new(lfx, lfy, lfz)
      l_up = DSP::Vec3.new(lux, luy, luz)
      rel_pos = DSP.listener_relative_coordinates(DSP::Vec3.new(px - lx, py - ly, pz - lz), l_fwd, l_up)
      rel_ori = DSP.listener_relative_coordinates(DSP::Vec3.new(ox, oy, oz), l_fwd, l_up)

      DSP::PannerSpatialParams.new(
        rel_pos, rel_ori, node.distance_model,
        node.ref_distance, node.max_distance, node.rolloff_factor,
        node.cone_inner_angle, node.cone_outer_angle, node.cone_outer_gain
      )
    end

    private def eval_channel_merger_quantum(
      node : ChannelMergerNode,
      count : Int32,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      conns = @inbound_connections[node.node_id]
      Array(AudioBus).new(count) do |frame|
        merged = Array(Float32).new(node.input_count, 0.0_f32)
        conns.each do |conn|
          next if conn.input >= node.input_count

          merged[conn.input] += output_bus_at(conn.source_id, conn.output, frame, node_outputs).downmix_mono
        end
        AudioBus.from_channels(merged)
      end
    end

    private def eval_worklet_quantum(
      node : AudioWorkletNode,
      inputs : Array(AudioBus),
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(AudioBus)
      in_ch = inputs.first?.try(&.channel_count) || 1
      out_counts = node.output_channel_count || [Math.max(in_ch, 1)]
      total_out_ch = Math.max(out_counts.sum, 1)

      unless node.active?
        return Array(AudioBus).new(count, AudioBus.silent(total_out_ch))
      end

      worklet_inputs = build_worklet_inputs_quantum(node, count, node_outputs)
      worklet_outputs = out_counts.map do |ch_count|
        Array(Slice(Float32)).new(Math.max(ch_count, 1)) { Slice(Float32).new(count, 0.0_f32) }
      end
      worklet_params = build_worklet_params_quantum(node, start_time, global_start, sample_dt, count, runtime, node_outputs)
      sr = sample_dt > 0.0 ? (1.0 / sample_dt).round.to_i : @sample_rate
      scope = WorkletScope.new(runtime.rendered_frames, start_time, sr)

      begin
        keep_going = node.processor.process(worklet_inputs, worklet_outputs, worklet_params, scope)
        node.active = false unless keep_going
      rescue ex : Exception
        node.handle_processor_error(ex)
        return Array(AudioBus).new(count, AudioBus.silent(total_out_ch))
      end

      Array(AudioBus).new(count) do |frame_idx|
        ch_vals = [] of Float32
        worklet_outputs.each do |port|
          port.each { |ch_slice| ch_vals << ch_slice[frame_idx] }
        end
        AudioBus.from_channels(ch_vals)
      end
    end

    # Builds real per-frame planar slices across the full quantum for each worklet input port.
    private def build_worklet_inputs_quantum(
      node : AudioWorkletNode,
      count : Int32,
      node_outputs : Array(Array(AudioBus)),
    ) : Array(Array(Slice(Float32)))
      Array(Array(Slice(Float32))).new(node.input_count) do |port_idx|
        conns = @inbound_connections[node.node_id].select { |conn| conn.input == port_idx }
        if conns.empty?
          [] of Slice(Float32)
        else
          mixed_frames = Array(AudioBus).new(count) do |frame|
            mix_connections_at_frame(conns, node.channel_config, frame, node_outputs)
          end
          ch_count = mixed_frames[0].channel_count
          Array(Slice(Float32)).new(ch_count) do |channel_idx|
            Slice(Float32).new(count) { |frame| mixed_frames[frame].channel_or_zero(channel_idx) }
          end
        end
      end
    end

    private def build_worklet_params_quantum(
      node : AudioWorkletNode,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      count : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Hash(String, Slice(Float32))
      result = {} of String => Slice(Float32)
      node.parameters.each do |name, param|
        if param.automation_rate.k_rate?
          val = eval_param_frame(param, 0, start_time, global_start, sample_dt, runtime, node_outputs)
          result[name] = Slice(Float32).new(1, val)
        else
          result[name] = Slice(Float32).new(count) do |frame_idx|
            eval_param_frame(param, frame_idx, start_time, global_start, sample_dt, runtime, node_outputs)
          end
        end
      end
      result
    end

    private def eval_param_frame(
      param : AudioParam,
      frame : Int32,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Float32
      sample_idx = param.automation_rate.k_rate? ? 0 : frame
      base_t = param.time_domain.global? ? global_start : start_time
      t = base_t + sample_idx.to_f64 * sample_dt

      mod_sum = 0.0_f32
      pid = param.id
      @param_connections.each do |conn|
        next unless conn.destination == pid

        mod_sum += param_connection_sample(conn, sample_idx, runtime, node_outputs)
      end

      param.clamp_value(param.value_at(t) + mod_sum)
    end

    private def param_connection_sample(
      conn : ParamConnection,
      frame : Int32,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Float32
      block = node_outputs[conn.source_id]
      if frame < block.size
        return extract_output_port(@nodes[conn.source_id], conn.output, block[frame]).downmix_mono
      end

      # Back-edge from a downstream node into a DelayNode param reads previous quantum
      prev = runtime.previous_quantum_outputs[conn.source_id]?
      if prev && frame < prev.size
        return extract_output_port(@nodes[conn.source_id], conn.output, prev[frame]).downmix_mono
      end
      0.0_f32
    end

    private def buffer_source_active?(
      node : AudioBufferSourceNode,
      time : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
    ) : Bool
      scheduled = node.start_scheduled? || !note.nil?
      return false if (note.nil? && node.ended?) || !scheduled

      if source_ended?(time, node.stop_time)
        node.ended = true if note.nil? && commit_source_state
        return false
      end

      start_t = node.start_scheduled? ? node.start_time : 0.0
      source_active?(time, start_t, node.stop_time)
    end

    private def effective_buffer_rate(
      node : AudioBufferSourceNode,
      frame : Int32,
      start_time : Float64,
      global_start : Float64,
      sample_dt : Float64,
      note : NoteEvent?,
      runtime : GraphRuntime,
      node_outputs : Array(Array(AudioBus)),
    ) : Float32
      rate = eval_param_frame(node.playback_rate, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      detune = eval_param_frame(node.detune, frame, start_time, global_start, sample_dt, runtime, node_outputs)
      rate *= 2.0_f32 ** (detune / 1200.0_f32)
      if n = note
        rate *= n.pitch_ratio unless source_drives_param?(node.node_id)
      end
      rate
    end

    private def buffer_source_finished?(
      node : AudioBufferSourceNode,
      buffer : AudioBuffer,
      src_time : Float64,
    ) : Bool
      DSP.buffer_source_duration_elapsed?(src_time, node.offset, node.duration) ||
        (!node.loop? && DSP.buffer_source_out_of_bounds?(src_time, buffer.duration))
    end

    private def sample_buffer_at(
      buffer : AudioBuffer,
      src_time : Float64,
      looping : Bool,
      loop_range : Tuple(Float64, Float64)?,
      rate : Float32,
      sample_dt : Float64,
    ) : AudioBus
      render_t = src_time
      eff_loop : Tuple(Float64, Float64)? = nil
      if looping
        ls, le = DSP.effective_loop_range(loop_range, buffer.duration)
        render_t = DSP.wrap_loop_source_time(render_t, ls, le, rate)
        eff_loop = {ls, le}
      end

      if rate.abs >= 8.0_f32
        buffer.bus_between(render_t, render_t + sample_dt * rate.to_f64, eff_loop)
      elsif lr = eff_loop
        buffer.bus_at_looping(render_t, lr[0], lr[1])
      else
        buffer.bus_at(render_t)
      end
    end

    private def render_sample_voice(
      sv : CompiledSampleVoice,
      note : NoteEvent,
      local_time : Float64,
      sequence_time : Float64,
      sample_dt : Float64,
      rt : SampleVoiceRuntime,
    ) : StereoFrame
      source = @nodes[sv.source_id].as(AudioBufferSourceNode)
      buffer = source.render_buffer
      return StereoFrame::ZERO unless buffer

      start_t = source.start_scheduled? ? source.start_time : 0.0
      if source_ended?(local_time, source.stop_time) || !source_active?(local_time, start_t, source.stop_time)
        return StereoFrame::ZERO
      end

      rate = cached_param_value(source.playback_rate, local_time, sequence_time, sample_dt, rt.playback_rate)
      detune = cached_param_value(source.detune, local_time, sequence_time, sample_dt, rt.detune)
      rate *= (2.0_f32 ** (detune / 1200.0_f32)) * note.pitch_ratio
      return StereoFrame::ZERO unless rate.finite?

      src_time = rt.source_time
      if src_time.nil?
        src_time = source.offset + Math.max(local_time - start_t, 0.0) * rate.to_f64
        rt.source_time = src_time
      end
      if DSP.buffer_source_duration_elapsed?(src_time, source.offset, source.duration) ||
         (!source.loop? && DSP.buffer_source_out_of_bounds?(src_time, buffer.duration))
        return StereoFrame::ZERO
      end

      bus = sample_buffer_at(buffer, src_time, source.loop?, source.loop_range, rate, sample_dt)
      rt.source_time = src_time + sample_dt * rate.to_f64

      env_gain = @nodes[sv.envelope_gain_id].as(GainNode).gain
      ch_gain = @nodes[sv.channel_gain_id].as(GainNode).gain
      pan_param = @nodes[sv.pan_id].as(StereoPannerNode).pan

      g_env = cached_param_value(env_gain, local_time, sequence_time, sample_dt, rt.envelope_gain)
      g_ch = cached_param_value(ch_gain, local_time, sequence_time, sample_dt, rt.channel_gain)
      pan = cached_param_value(pan_param, local_time, sequence_time, sample_dt, rt.pan)
      total_gain = g_env * g_ch

      if bus.channel_count == 1
        DSP.stereo_panner_mono(bus.channel(0) * total_gain, pan)
      else
        DSP.stereo_panner_frame(bus.to_frame * total_gain, pan)
      end
    end

    private def cached_param_value(
      param : AudioParam,
      local_time : Float64,
      sequence_time : Float64,
      sample_dt : Float64,
      rt : ParamTimelineRuntime,
    ) : Float32
      t = param.time_domain.global? ? sequence_time : local_time
      auto_t = param.automation_rate.k_rate? ? DSP.k_rate_quantum_start(t, sample_dt) : t
      param.value_at_monotonic(auto_t, rt)
    end

    private def source_active?(time : Float64, start_time : Float64, stop_time : Float64?) : Bool
      time >= start_time && (stop_time.nil? || time < stop_time)
    end

    private def source_ended?(time : Float64, stop_time : Float64?) : Bool
      !stop_time.nil? && time >= stop_time
    end

    private def source_drives_param?(node_id : Int32) : Bool
      @param_connections.any? { |conn| conn.source_id == node_id }
    end

    private def self.topological_sort(context : AudioContext, indegree : Array(Int32)) : Array(Int32)
      queue = Deque(Int32).new
      indegree.each_with_index { |deg, idx| queue.push(idx) if deg == 0 }
      order = Array(Int32).new(context.nodes.size)

      while !queue.empty?
        nid = queue.shift
        order << nid
        context.connections.each do |conn|
          next if conn.source_id != nid || context.delay_node?(conn.destination_id)

          indegree[conn.destination_id] -= 1
          queue.push(conn.destination_id) if indegree[conn.destination_id] == 0
        end
        context.param_connections.each do |conn|
          target = conn.destination.node_id
          next if conn.source_id != nid || target == ParamId::LISTENER_NODE_ID || context.delay_node?(target)

          indegree[target] -= 1
          queue.push(target) if indegree[target] == 0
        end
      end

      order
    end

    private def self.detect_delay_cycles(context : AudioContext) : Array(Bool)
      Array(Bool).new(context.nodes.size) do |idx|
        next false unless context.nodes[idx].is_a?(DelayNode)

        in_conn_cycle = context.connections.any? do |conn|
          conn.source_id == idx && (conn.destination_id == idx || context.has_path?(conn.destination_id, idx))
        end
        in_param_cycle = context.param_connections.any? do |conn|
          conn.source_id == idx &&
            conn.destination.node_id != ParamId::LISTENER_NODE_ID &&
            context.has_path?(conn.destination.node_id, idx)
        end
        in_conn_cycle || in_param_cycle
      end
    end

    private def self.detect_sample_voice(context : AudioContext) : CompiledSampleVoice?
      return unless sample_voice_shape?(context)

      source_id = context.nodes.index(&.is_a?(AudioBufferSourceNode))
      pan_id = context.nodes.index(&.is_a?(StereoPannerNode))
      return unless source_id && pan_id

      gains = find_sample_voice_gains(context, source_id, pan_id)
      return unless gains
      CompiledSampleVoice.new(source_id, gains[0], gains[1], pan_id)
    end

    private def self.sample_voice_shape?(context : AudioContext) : Bool
      context.param_connections.empty? && context.nodes.size == 5 && context.connections.size == 4
    end

    private def self.find_sample_voice_gains(context : AudioContext, source_id : Int32, pan_id : Int32) : {Int32, Int32}?
      conns = context.connections
      return unless has_edge?(conns, pan_id, 0)

      gain_ids = [] of Int32
      context.nodes.each_with_index { |node, idx| gain_ids << idx if node.is_a?(GainNode) }
      return unless gain_ids.size == 2

      ch_gain_id = gain_ids.find { |gid| has_edge?(conns, gid, pan_id) }
      return unless ch_gain_id

      env_gain_id = gain_ids.find { |gid| gid != ch_gain_id && has_edge?(conns, gid, ch_gain_id) }
      return unless env_gain_id && has_edge?(conns, source_id, env_gain_id)
      {env_gain_id, ch_gain_id}
    end

    private def self.has_edge?(conns, src : Int32, dst : Int32) : Bool
      conns.any? { |conn| conn.source_id == src && conn.destination_id == dst }
    end
  end
end
