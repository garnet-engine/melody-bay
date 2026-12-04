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
    property biquad_state : DSP::BiquadState = DSP::BiquadState.new
    property iir_x_history : Array(AudioBus) = [] of AudioBus
    property iir_y_history : Array(AudioBus) = [] of AudioBus
    property convolver_history : Array(AudioBus) = [] of AudioBus
    property waveshaper_prev : AudioBus? = nil
    property compressor_state : DSP::CompressorState = DSP::CompressorState.new
    property worklet_quantum_start : Float64? = nil
    property worklet_quantum_outputs : Array(AudioBus) = [] of AudioBus
  end

  # Graph-wide runtime state holding per-node states and quantum buffers.
  class GraphRuntime
    getter node_states : Array(NodeRuntime)
    property k_rate_quantum_start : Float64? = nil
    property k_rate_outputs : Array(AudioBus) = [] of AudioBus
    property render_quantum_start : Float64? = nil
    property current_quantum_outputs : Array(Array(AudioBus)) = [] of Array(AudioBus)
    property previous_quantum_outputs : Array(Array(AudioBus)) = [] of Array(AudioBus)

    def initialize(node_count : Int32)
      @node_states = Array(NodeRuntime).new(node_count) { NodeRuntime.new }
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

  # Topologically compiled, executable WebAudio audio graph.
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
        next if conn.destination.node_id == ParamId::LISTENER_NODE_ID

        indegree[conn.destination.node_id] += 1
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
        context.nodes,
        context.connections.dup,
        inbound,
        context.param_connections.dup,
        delay_cycles,
        order,
        order_index,
        sample_voice,
        context.listener,
        context.sample_rate,
        context.destination.max_channel_count
      )
    end

    def create_runtime : GraphRuntime
      GraphRuntime.new(@nodes.size)
    end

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
      rendered = Array(AudioBus).new(count)
      outputs = Array(AudioBus).new(@nodes.size, AudioBus.silent(1))

      count.times do |frame|
        @nodes.size.times { |i| outputs[i] = AudioBus.silent(1) }
        t = start_time + frame.to_f64 * sample_dt
        gt = global_start + frame.to_f64 * sample_dt
        rendered << render_sample(t, gt, sample_dt, commit_source_state, note, runtime, outputs)
      end

      rendered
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

    private def render_sample(
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      outputs : Array(AudioBus),
    ) : AudioBus
      q_start = DSP.k_rate_quantum_start(time, sample_dt)
      frame_offset = if sample_dt.finite? && sample_dt > 0.0
                       Math.max(((time - q_start) / sample_dt).round.to_i, 0)
                     else
                       0
                     end

      rotate_quantum_buffers!(runtime, q_start)
      k_rate_outs = cached_k_rate_outputs(runtime, q_start)

      @order.each do |nid|
        node = @nodes[nid]
        input = mix_node_inputs(nid, node, outputs)
        outputs[nid] = evaluate_node(
          node, input, time, global_time, q_start, frame_offset, sample_dt,
          commit_source_state, note, runtime, outputs, k_rate_outs
        )
      end

      commit_delay_feedback!(runtime, outputs)
      record_quantum_outputs!(runtime, q_start, frame_offset, outputs)

      dest_bus = outputs[0]
      dest_cfg = ChannelConfig.new(@destination_channels, ChannelCountMode::Explicit, ChannelInterpretation::Speakers)
      dest_bus.apply_channel_config(dest_cfg)
    end

    private def rotate_quantum_buffers!(runtime : GraphRuntime, q_start : Float64) : Nil
      prev_start = runtime.render_quantum_start
      if prev_start.nil? || (prev_start - q_start).abs > Float64::EPSILON
        runtime.previous_quantum_outputs = runtime.current_quantum_outputs
        runtime.current_quantum_outputs = [] of Array(AudioBus)
        runtime.render_quantum_start = q_start
      end
    end

    private def cached_k_rate_outputs(runtime : GraphRuntime, q_start : Float64) : Array(AudioBus)?
      cached = runtime.k_rate_quantum_start
      return unless cached && (cached - q_start).abs <= Float64::EPSILON

      runtime.k_rate_outputs
    end

    private def record_quantum_outputs!(
      runtime : GraphRuntime,
      q_start : Float64,
      frame_offset : Int32,
      outputs : Array(AudioBus),
    ) : Nil
      if frame_offset == 0
        runtime.k_rate_quantum_start = q_start
        runtime.k_rate_outputs = outputs.dup
      end
      runtime.current_quantum_outputs << outputs.dup
    end

    private def mix_node_inputs(
      nid : Int32,
      node : AudioNode,
      outputs : Array(AudioBus),
    ) : AudioBus
      inbound = @inbound_connections[nid]
      return AudioBus.silent(1) if inbound.empty?

      is_delay = node.is_a?(DelayNode)
      target_order = @order_index[nid]
      target_cfg = node.channel_config
      mixed = AudioBus.silent(1)
      has_input = false

      inbound.each do |conn|
        # Back-edges into a DelayNode are accumulated into the delay line after downstream nodes run.
        next if is_delay && @order_index[conn.source_id] >= target_order

        src_bus = output_bus(conn.source_id, conn.output, outputs)
        adapted = src_bus.apply_channel_config(target_cfg)
        mixed = has_input ? (mixed + adapted) : adapted
        has_input = true
      end

      mixed
    end

    private def commit_delay_feedback!(runtime : GraphRuntime, outputs : Array(AudioBus)) : Nil
      @nodes.each_with_index do |node, nid|
        next unless node.is_a?(DelayNode) && @delay_cycle_nodes[nid]

        state = runtime.node_states[nid]
        buf = state.delay_buffer
        next if buf.empty?

        written_idx = (state.delay_write_index + buf.size - 1) % buf.size
        target_order = @order_index[nid]
        target_cfg = node.channel_config

        @inbound_connections[nid].each do |conn|
          next unless @order_index[conn.source_id] >= target_order

          fb_bus = output_bus(conn.source_id, conn.output, outputs).apply_channel_config(target_cfg)
          buf[written_idx] = buf[written_idx] + fb_bus
        end
      end
    end

    private def output_bus(source_id : Int32, output_idx : Int32, outputs : Array(AudioBus)) : AudioBus
      src = @nodes[source_id]
      bus = outputs[source_id]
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

    private def evaluate_node(
      node : AudioNode,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      q_start : Float64,
      frame_offset : Int32,
      sample_dt : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
      runtime : GraphRuntime,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      state = runtime.node_states[node.node_id]
      if src_bus = evaluate_source_node(
           node, state, time, global_time, sample_dt, commit_source_state, note, outputs, k_rate_outs
         )
        return src_bus
      end
      if fx_bus = evaluate_effect_node(node, state, input, time, global_time, sample_dt, outputs, k_rate_outs)
        return fx_bus
      end
      evaluate_routing_node(node, state, input, time, global_time, q_start, frame_offset, sample_dt, outputs, k_rate_outs)
    end

    private def evaluate_source_node(
      node : AudioNode,
      state : NodeRuntime,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus?
      case node
      when ConstantSourceNode
        eval_constant(node, time, global_time, sample_dt, commit_source_state, note, outputs, k_rate_outs)
      when OscillatorNode
        eval_oscillator(node, state, time, global_time, sample_dt, commit_source_state, note, outputs, k_rate_outs)
      when AudioBufferSourceNode
        eval_buffer_source(node, state, time, global_time, sample_dt, commit_source_state, note, outputs, k_rate_outs)
      when SoundDataSourceNode
        eval_sound_data_source(node, state, time, sample_dt, commit_source_state)
      end
    end

    private def evaluate_effect_node(
      node : AudioNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus?
      case node
      when GainNode
        input.scaled(eval_param(node.gain, time, global_time, sample_dt, outputs, k_rate_outs))
      when StereoPannerNode
        pan = eval_param(node.pan, time, global_time, sample_dt, outputs, k_rate_outs).clamp(-1.0_f32, 1.0_f32)
        DSP.stereo_panner_bus(input, pan)
      when BiquadFilterNode
        eval_biquad(node, state, input, time, global_time, sample_dt, outputs, k_rate_outs)
      when IIRFilterNode
        DSP.process_iir(input, node.feedforward, node.feedback, state.iir_x_history, state.iir_y_history)
      when DelayNode
        eval_delay(node, state, input, time, global_time, sample_dt, outputs, k_rate_outs)
      when WaveShaperNode
        eval_waveshaper(node, state, input)
      when DynamicsCompressorNode
        eval_compressor(node, state, input, time, global_time, sample_dt, outputs, k_rate_outs)
      when ConvolverNode
        eval_convolver(node, state, input)
      end
    end

    private def evaluate_routing_node(
      node : AudioNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      q_start : Float64,
      frame_offset : Int32,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      case node
      when AudioDestinationNode
        input
      when AnalyserNode
        node.state.push_bus(input)
        input
      when PannerNode
        eval_panner(node, input, time, global_time, sample_dt, outputs, k_rate_outs)
      when ChannelSplitterNode
        node.output_count > 0 ? input : AudioBus.silent(1)
      when ChannelMergerNode
        eval_channel_merger(node, outputs)
      when AudioWorkletNode
        eval_worklet(node, state, input, time, global_time, q_start, frame_offset, sample_dt, outputs, k_rate_outs)
      else
        input
      end
    end

    private def eval_constant(
      node : ConstantSourceNode,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      scheduled = node.start_scheduled? || !note.nil?
      start_t = node.start_scheduled? ? node.start_time : 0.0
      return AudioBus.silent(1) if node.ended? || !scheduled

      if source_ended?(time, node.stop_time)
        node.ended = true if commit_source_state
        return AudioBus.silent(1)
      end
      return AudioBus.silent(1) unless source_active?(time, start_t, node.stop_time)

      AudioBus.mono(eval_param(node.offset, time, global_time, sample_dt, outputs, k_rate_outs))
    end

    private def eval_oscillator(
      node : OscillatorNode,
      state : NodeRuntime,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      scheduled = node.start_scheduled? || !note.nil?
      start_t = node.start_scheduled? ? node.start_time : 0.0
      return AudioBus.silent(1) if node.ended? || !scheduled

      if source_ended?(time, node.stop_time)
        node.ended = true if commit_source_state
        return AudioBus.silent(1)
      end
      return AudioBus.silent(1) unless source_active?(time, start_t, node.stop_time)

      freq = eval_param(node.frequency, time, global_time, sample_dt, outputs, k_rate_outs)
      if n = note
        freq *= n.pitch_ratio unless source_drives_param?(node.node_id)
      end
      detune = eval_param(node.detune, time, global_time, sample_dt, outputs, k_rate_outs)
      freq *= 2.0_f32 ** (detune / 1200.0_f32)

      sample = node.waveform.sample_phase(state.phase.to_f32)
      if freq.finite?
        next_phase = state.phase + Math.max(freq, 0.0_f32).to_f64 * sample_dt
        state.phase = next_phase - next_phase.floor
      end
      AudioBus.mono(sample)
    end

    private def eval_buffer_source(
      node : AudioBufferSourceNode,
      state : NodeRuntime,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      commit_source_state : Bool,
      note : NoteEvent?,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      buffer = node.render_buffer
      return AudioBus.silent(1) unless buffer
      return AudioBus.silent(1) unless buffer_source_active?(node, time, commit_source_state, note)

      rate = effective_buffer_rate(node, time, global_time, sample_dt, note, outputs, k_rate_outs)
      return AudioBus.silent(buffer.number_of_channels) unless rate.finite?

      start_t = node.start_scheduled? ? node.start_time : 0.0
      src_time = state.source_time || (node.offset + Math.max(time - start_t, 0.0) * rate.to_f64)
      state.source_time = src_time

      if buffer_source_finished?(node, buffer, src_time)
        node.ended = true if note.nil? && commit_source_state
        return AudioBus.silent(buffer.number_of_channels)
      end

      bus = sample_buffer_at(buffer, src_time, node.loop?, node.loop_range, rate, sample_dt)
      state.source_time = src_time + sample_dt * rate.to_f64
      bus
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
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      note : NoteEvent?,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : Float32
      rate = eval_param(node.playback_rate, time, global_time, sample_dt, outputs, k_rate_outs)
      detune = eval_param(node.detune, time, global_time, sample_dt, outputs, k_rate_outs)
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

    private def eval_sound_data_source(
      node : SoundDataSourceNode,
      state : NodeRuntime,
      time : Float64,
      sample_dt : Float64,
      commit_source_state : Bool,
    ) : AudioBus
      return AudioBus.silent(1) if node.ended? || !node.start_scheduled?

      if source_ended?(time, node.stop_time)
        node.ended = true if commit_source_state
        return AudioBus.silent(1)
      end
      return AudioBus.silent(1) unless source_active?(time, node.start_time, node.stop_time)

      src_time = state.source_time || Math.max(time - node.start_time, 0.0)
      if src_time >= node.buffer.duration
        node.ended = true if commit_source_state
        return AudioBus.silent(1)
      end
      bus = node.buffer.bus_at(src_time)
      state.source_time = src_time + sample_dt
      bus
    end

    private def eval_biquad(
      node : BiquadFilterNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      freq = eval_param(node.frequency, time, global_time, sample_dt, outputs, k_rate_outs)
      detune = eval_param(node.detune, time, global_time, sample_dt, outputs, k_rate_outs)
      q = eval_param(node.q, time, global_time, sample_dt, outputs, k_rate_outs)
      gain = eval_param(node.gain, time, global_time, sample_dt, outputs, k_rate_outs)
      eff_freq = Math.max(freq * (2.0_f32 ** (detune / 1200.0_f32)), 1.0_f32)
      coeffs = DSP::BiquadCoefficients.compute(node.filter_type, eff_freq, q, gain, 1.0 / sample_dt)
      state.biquad_state.process(input, coeffs)
    end

    private def eval_delay(
      node : DelayNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      delay_s = Math.max(eval_param(node.delay_time, time, global_time, sample_dt, outputs, k_rate_outs).to_f64, 0.0)
      delay_s = Math.min(delay_s, node.max_delay_time)
      delay_samples = Math.max(delay_s / sample_dt, 0.0)
      if @delay_cycle_nodes[node.node_id]
        delay_samples = Math.max(delay_samples, RENDER_QUANTUM_SIZE.to_f64)
      end

      buf_len = delay_samples.ceil.to_i + 2
      if state.delay_buffer.size != buf_len ||
         (state.delay_buffer.first? && state.delay_buffer[0].channel_count != input.channel_count)
        state.delay_buffer = Array(AudioBus).new(buf_len, AudioBus.silent(input.channel_count))
        state.delay_write_index = 0
      end

      delayed = DSP.process_delay_sample(state.delay_buffer, state.delay_write_index, input, delay_samples)
      state.delay_write_index = (state.delay_write_index + 1) % state.delay_buffer.size
      delayed
    end

    private def eval_waveshaper(node : WaveShaperNode, state : NodeRuntime, input : AudioBus) : AudioBus
      if curve = node.curve
        shaped = DSP.process_waveshaper(input, curve, node.oversample, state.waveshaper_prev)
        state.waveshaper_prev = input
        shaped
      else
        state.waveshaper_prev = input
        input
      end
    end

    private def eval_compressor(
      node : DynamicsCompressorNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      params = DSP::CompressorParams.new(
        eval_param(node.threshold, time, global_time, sample_dt, outputs, k_rate_outs),
        eval_param(node.knee, time, global_time, sample_dt, outputs, k_rate_outs),
        eval_param(node.ratio, time, global_time, sample_dt, outputs, k_rate_outs),
        eval_param(node.attack, time, global_time, sample_dt, outputs, k_rate_outs),
        eval_param(node.release, time, global_time, sample_dt, outputs, k_rate_outs),
        sample_dt
      )
      compressed, reduction_db = state.compressor_state.process(input, params)
      node.reduction = reduction_db
      compressed
    end

    private def eval_convolver(node : ConvolverNode, state : NodeRuntime, input : AudioBus) : AudioBus
      if buf = node.buffer
        DSP.process_convolver(input, buf, node.buffer_normalize?, state.convolver_history)
      else
        AudioBus.silent(1)
      end
    end

    private def eval_panner(
      node : PannerNode,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      px = eval_param(node.position_x, time, global_time, sample_dt, outputs, k_rate_outs)
      py = eval_param(node.position_y, time, global_time, sample_dt, outputs, k_rate_outs)
      pz = eval_param(node.position_z, time, global_time, sample_dt, outputs, k_rate_outs)
      ox = eval_param(node.orientation_x, time, global_time, sample_dt, outputs, k_rate_outs)
      oy = eval_param(node.orientation_y, time, global_time, sample_dt, outputs, k_rate_outs)
      oz = eval_param(node.orientation_z, time, global_time, sample_dt, outputs, k_rate_outs)

      l_pos = @listener.position_at(time)
      l_fwd = @listener.forward_at(time)
      l_up = @listener.up_at(time)

      rel_pos = DSP.listener_relative_coordinates(
        DSP::Vec3.new(px - l_pos.x, py - l_pos.y, pz - l_pos.z), l_fwd, l_up
      )
      rel_ori = DSP.listener_relative_coordinates(DSP::Vec3.new(ox, oy, oz), l_fwd, l_up)

      DSP.pan_position(
        input,
        DSP::PannerSpatialParams.new(
          rel_pos, rel_ori, node.distance_model,
          node.ref_distance, node.max_distance, node.rolloff_factor,
          node.cone_inner_angle, node.cone_outer_angle, node.cone_outer_gain
        )
      )
    end

    private def eval_channel_merger(node : ChannelMergerNode, outputs : Array(AudioBus)) : AudioBus
      merged = Array(Float32).new(node.input_count, 0.0_f32)
      @inbound_connections[node.node_id].each do |conn|
        next if conn.input >= node.input_count

        src_bus = output_bus(conn.source_id, conn.output, outputs)
        merged[conn.input] += src_bus.downmix_mono
      end
      AudioBus.from_channels(merged)
    end

    private def eval_worklet(
      node : AudioWorkletNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      q_start : Float64,
      frame_offset : Int32,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : AudioBus
      needs_quantum = state.worklet_quantum_start.nil? ||
                      ((state.worklet_quantum_start || 0.0) - q_start).abs > Float64::EPSILON ||
                      state.worklet_quantum_outputs.size != RENDER_QUANTUM_SIZE

      if needs_quantum
        run_worklet_quantum!(node, state, input, time, global_time, q_start, sample_dt, outputs, k_rate_outs)
      end

      state.worklet_quantum_outputs[frame_offset]? || AudioBus.silent(1)
    end

    private def run_worklet_quantum!(
      node : AudioWorkletNode,
      state : NodeRuntime,
      input : AudioBus,
      time : Float64,
      global_time : Float64,
      q_start : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : Nil
      out_counts = node.output_channel_count || [Math.max(input.channel_count, 1)]
      total_out_ch = Math.max(out_counts.sum, 1)

      unless node.active?
        state.worklet_quantum_start = q_start
        state.worklet_quantum_outputs = Array(AudioBus).new(RENDER_QUANTUM_SIZE, AudioBus.silent(total_out_ch))
        return
      end

      worklet_inputs = build_worklet_inputs(node, outputs)
      worklet_outputs = out_counts.map do |ch_count|
        Array(Slice(Float32)).new(Math.max(ch_count, 1)) { Slice(Float32).new(RENDER_QUANTUM_SIZE, 0.0_f32) }
      end
      worklet_params = build_worklet_params(node, q_start, global_time - (time - q_start), sample_dt, outputs, k_rate_outs)

      keep_going = node.processor.process(worklet_inputs, worklet_outputs, worklet_params)
      node.active = false unless keep_going

      state.worklet_quantum_start = q_start
      state.worklet_quantum_outputs = Array(AudioBus).new(RENDER_QUANTUM_SIZE) do |frame_idx|
        ch_vals = [] of Float32
        worklet_outputs.each do |port|
          port.each { |ch_slice| ch_vals << ch_slice[frame_idx] }
        end
        AudioBus.from_channels(ch_vals)
      end
    end

    private def build_worklet_inputs(node : AudioWorkletNode, outputs : Array(AudioBus)) : Array(Array(Slice(Float32)))
      Array(Array(Slice(Float32))).new(node.input_count) do |port_idx|
        conns = @inbound_connections[node.node_id].select { |conn| conn.input == port_idx }
        if conns.empty?
          [] of Slice(Float32)
        else
          mixed = AudioBus.silent(1)
          conns.each_with_index do |conn, idx|
            src = output_bus(conn.source_id, conn.output, outputs).apply_channel_config(node.channel_config)
            mixed = idx == 0 ? src : (mixed + src)
          end
          Array(Slice(Float32)).new(mixed.channel_count) do |channel_idx|
            Slice(Float32).new(RENDER_QUANTUM_SIZE, mixed.channel(channel_idx))
          end
        end
      end
    end

    private def build_worklet_params(
      node : AudioWorkletNode,
      q_start : Float64,
      global_q_start : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : Hash(String, Slice(Float32))
      result = {} of String => Slice(Float32)
      node.parameters.each do |name, param|
        if param.automation_rate.k_rate?
          val = eval_param(param, q_start, global_q_start, sample_dt, outputs, k_rate_outs)
          result[name] = Slice(Float32).new(1, val)
        else
          result[name] = Slice(Float32).new(RENDER_QUANTUM_SIZE) do |frame_idx|
            t = q_start + frame_idx.to_f64 * sample_dt
            gt = global_q_start + frame_idx.to_f64 * sample_dt
            eval_param(param, t, gt, sample_dt, outputs, k_rate_outs)
          end
        end
      end
      result
    end

    private def eval_param(
      param : AudioParam,
      time : Float64,
      global_time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : Float32
      timeline_t = param.time_domain.global? ? global_time : time
      auto_t = param.automation_rate.k_rate? ? DSP.k_rate_quantum_start(timeline_t, sample_dt) : timeline_t

      mod_sum = 0.0_f32
      pid = param.id
      @param_connections.each do |conn|
        next unless conn.destination == pid

        mod_sum += param_connection_value(conn, param.automation_rate, time, sample_dt, outputs, k_rate_outs)
      end

      param.clamp_value(param.value_at(auto_t) + mod_sum)
    end

    private def param_connection_value(
      conn : ParamConnection,
      rate : AutomationRate,
      time : Float64,
      sample_dt : Float64,
      outputs : Array(AudioBus),
      k_rate_outs : Array(AudioBus)?,
    ) : Float32
      sample_t = rate.k_rate? ? DSP.k_rate_quantum_start(time, sample_dt) : time
      if (sample_t - time).abs <= Float64::EPSILON
        return output_bus(conn.source_id, conn.output, outputs).downmix_mono
      end
      if k_outs = k_rate_outs
        return output_bus(conn.source_id, conn.output, k_outs).downmix_mono
      end

      output_bus(conn.source_id, conn.output, outputs).downmix_mono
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
          next if conn.source_id != nid || conn.destination.node_id == ParamId::LISTENER_NODE_ID

          indegree[conn.destination.node_id] -= 1
          queue.push(conn.destination.node_id) if indegree[conn.destination.node_id] == 0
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
