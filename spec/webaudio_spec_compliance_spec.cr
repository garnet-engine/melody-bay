require "./spec_helper"

class ScopeAndPortWorkletProcessor < MelodyBay::AudioWorkletProcessor
  getter seen_frames : Array(Int64) = [] of Int64
  getter seen_sample_rate : Int32 = 0
  getter received_gain : Float32 = 1.0_f32

  def process(
    inputs : Array(Array(Slice(Float32))),
    outputs : Array(Array(Slice(Float32))),
    parameters : Hash(String, Slice(Float32)),
  ) : Bool
    process(inputs, outputs, parameters, MelodyBay::WorkletScope.new(0_i64, 0.0, 48_000))
  end

  def process(
    inputs : Array(Array(Slice(Float32))),
    outputs : Array(Array(Slice(Float32))),
    parameters : Hash(String, Slice(Float32)),
    scope : MelodyBay::WorkletScope,
  ) : Bool
    @seen_frames << scope.current_frame
    @seen_sample_rate = scope.sample_rate

    port.drain do |msg|
      if msg.is_a?(Float32)
        @received_gain = msg
        port.post_message("ack")
      end
    end

    in_port = inputs.first?
    out_port = outputs.first?
    mod = parameters["mod"]?
    if in_port && out_port && (in_ch = in_port.first?) && (out_ch = out_port.first?)
      out_ch.size.times do |i|
        m = mod ? (mod.size == 1 ? mod[0] : mod[i]) : 1.0_f32
        out_ch[i] = in_ch[i] * @received_gain * m
      end
    end
    true
  end
end

class CrashingWorkletProcessor < MelodyBay::AudioWorkletProcessor
  def process(
    inputs : Array(Array(Slice(Float32))),
    outputs : Array(Array(Slice(Float32))),
    parameters : Hash(String, Slice(Float32)),
  ) : Bool
    _ = inputs
    _ = outputs
    _ = parameters
    raise "worklet failure"
  end
end

describe "MelodyBay WebAudio Spec Compliance & Crystal/Garnet Adaptations" do
  describe "Quantum-based AudioWorkletNode, registry, scope, port, and errors" do
    it "passes real 128-sample waveforms and a-rate params to AudioWorkletProcessor" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 256, 8_000)
      osc = MelodyBay::OscillatorNode.new(ctx, type: MelodyBay::Waveform::Sine, frequency: 250.0_f32)
      osc.start(0.0)

      ctx.audio_worklet.register_processor("scope-port") do |_opts|
        ScopeAndPortWorkletProcessor.new
      end

      opts = MelodyBay::AudioWorkletNodeOptions.new(
        number_of_inputs: 1,
        number_of_outputs: 1,
        parameter_descriptors: [
          MelodyBay::AudioWorkletParameterDescriptor.new("mod", 1.0_f32, 0.0_f32, 2.0_f32, MelodyBay::AutomationRate::ARate),
        ]
      )
      worklet = MelodyBay::AudioWorkletNode.new(ctx, "scope-port", opts)
      if mod_param = worklet.param("mod")
        mod_param.set_value_at_time(0.5_f32, 0.0)
        mod_param.linear_ramp_to_value_at_time(1.5_f32, 128.0 / 8_000.0)
      else
        fail "expected mod param"
      end

      acks = [] of MelodyBay::WorkletMessage
      worklet.port.on_message { |msg| acks << msg }
      worklet.port.post_message(0.5_f32)

      osc.connect(worklet)
      worklet.connect(ctx.destination)

      buf = ctx.start_rendering
      data = buf.channel_data(0)
      # Input sine wave must vary across the first quantum (not be stuck at frame 0 == 0.0!)
      max_abs = data[0, 128].max_of(&.abs)
      max_abs.should be > 0.2_f32
      # Verify WorkletScope and bidirectional WorkletPort messaging
      proc = worklet.processor.as(ScopeAndPortWorkletProcessor)
      proc.seen_frames.should eq([0_i64, 128_i64])
      proc.seen_sample_rate.should eq(8_000)
      acks.should eq(["ack"])
    end

    it "catches processor exceptions and invokes on_processor_error" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 128, 8_000)
      worklet = ctx.create_audio_worklet_node(CrashingWorkletProcessor.new)
      caught = nil
      worklet.on_processor_error { |ex| caught = ex.message }
      worklet.connect(ctx.destination)

      buf = ctx.start_rendering
      caught.should eq("worklet failure")
      worklet.active?.should be_false
      buf.channel_data(0)[0].should eq(0.0_f32)
    end
  end

  describe "DSP spec fixes" do
    it "preserves DelayNode buffer when delay_time is modulated and supports param feedback cycles" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 512, 8_000)
      src = MelodyBay::ConstantSourceNode.new(ctx, offset: 1.0_f32)
      src.start(0.0)
      delay = MelodyBay::DelayNode.new(ctx, max_delay_time: 0.1)
      delay.delay_time.set_value_at_time(0.005_f32, 0.0)
      delay.delay_time.linear_ramp_to_value_at_time(0.015_f32, 0.04)
      src.connect(delay)
      delay.connect(ctx.destination)

      buf = ctx.start_rendering
      # Signal must remain continuous (never wiped to 0.0 mid-ramp)
      buf.channel_data(0)[200].should be_close(1.0_f32, 0.01_f32)
      buf.channel_data(0)[300].should be_close(1.0_f32, 0.01_f32)

      # Feedback loop into DelayNode.delay_time param must compile and render without Cycle error
      fb_ctx = MelodyBay::OfflineAudioContext.new(1, 256, 8_000)
      fb_src = MelodyBay::ConstantSourceNode.new(fb_ctx, offset: 0.02_f32)
      fb_src.start(0.0)
      fb_delay = MelodyBay::DelayNode.new(fb_ctx, max_delay_time: 0.5)
      fb_gain = MelodyBay::GainNode.new(fb_ctx, gain: 0.01_f32)
      fb_src.connect(fb_delay)
      fb_delay.connect(fb_gain)
      fb_gain.connect(fb_delay.delay_time)
      fb_delay.connect(fb_ctx.destination)
      fb_buf = fb_ctx.start_rendering
      fb_buf.length.should eq(256)
    end

    it "matches W3C §1.16.4 BiquadFilterNode dB Q and fixed shelf slope" do
      ctx = MelodyBay::AudioContext.new(48_000)
      lp = MelodyBay::BiquadFilterNode.new(ctx, type: MelodyBay::BiquadFilterType::Lowpass, frequency: 1_000.0_f32, q: 0.0_f32)
      mags = Slice(Float32).new(1, 0.0_f32)
      phases = Slice(Float32).new(1, 0.0_f32)
      lp.get_frequency_response([1_000.0_f32], mags, phases)
      # W3C lowpass with Q = 0 dB has |H(fc)| == 1.0 (0 dB), not overdamped 0.0001
      mags[0].should be_close(1.0_f32, 0.02_f32)

      lp.q.set_value(6.0_f32)
      lp.get_frequency_response([1_000.0_f32], mags, phases)
      # +6 dB resonance at cutoff -> ~2.0 linear gain
      mags[0].should be_close(1.995_f32, 0.05_f32)

      # Lowshelf ignores Q (fixed S = 1)
      ls1 = MelodyBay::BiquadFilterNode.new(ctx, type: MelodyBay::BiquadFilterType::Lowshelf, frequency: 1_000.0_f32, gain: 6.0_f32, q: 0.5_f32)
      ls2 = MelodyBay::BiquadFilterNode.new(ctx, type: MelodyBay::BiquadFilterType::Lowshelf, frequency: 1_000.0_f32, gain: 6.0_f32, q: 5.0_f32)
      m1 = Slice(Float32).new(1, 0.0_f32)
      m2 = Slice(Float32).new(1, 0.0_f32)
      p1 = Slice(Float32).new(1, 0.0_f32)
      p2 = Slice(Float32).new(1, 0.0_f32)
      ls1.get_frequency_response([1_000.0_f32], m1, p1)
      ls2.get_frequency_response([1_000.0_f32], m2, p2)
      m1[0].should be_close(m2[0], 0.0001_f32)
    end

    it "computes W3C 3D azimuth, supports HRTF, and honors AudioListener param modulation" do
      # Source almost straight ahead at (1, 0, -100) should be nearly centered (L ≈ R)
      ctx = MelodyBay::OfflineAudioContext.new(2, 32, 48_000)
      src = MelodyBay::ConstantSourceNode.new(ctx, offset: 1.0_f32)
      src.start(0.0)
      panner = MelodyBay::PannerNode.new(ctx, position_x: 1.0_f32, position_z: -100.0_f32)
      src.connect(panner)
      panner.connect(ctx.destination)
      buf = ctx.start_rendering
      (buf.channel_data(0)[0] - buf.channel_data(1)[0]).abs.should be < 0.001_f32

      # Source at 90 degrees right (0.5, 0, 0) should pan hard right (L ≈ 0, R > 0)
      ctx2 = MelodyBay::OfflineAudioContext.new(2, 32, 48_000)
      src2 = MelodyBay::ConstantSourceNode.new(ctx2, offset: 1.0_f32)
      src2.start(0.0)
      panner2 = MelodyBay::PannerNode.new(ctx2, position_x: 0.5_f32, position_z: 0.0_f32)
      src2.connect(panner2)
      panner2.connect(ctx2.destination)
      buf2 = ctx2.start_rendering
      buf2.channel_data(0)[0].should be_close(0.0_f32, 0.001_f32)
      buf2.channel_data(1)[0].should be > 0.9_f32

      # HRTF mode produces binaural ITD/ILD difference and restricts params to k-rate
      hrtf_ctx = MelodyBay::OfflineAudioContext.new(2, 128, 48_000)
      imp = MelodyBay::AudioBuffer.from_mono(48_000, [1.0_f32, 0.0_f32, 0.0_f32, 0.0_f32])
      bs = MelodyBay::AudioBufferSourceNode.new(hrtf_ctx, buffer: imp)
      bs.start(0.0)
      hrtf = MelodyBay::PannerNode.new(hrtf_ctx, panning_model: MelodyBay::PanningModel::Hrtf, position_x: 2.0_f32, position_z: 0.0_f32)
      expect_raises(MelodyBay::GraphError) do
        hrtf.position_x.automation_rate = MelodyBay::AutomationRate::ARate
      end
      bs.connect(hrtf)
      hrtf.connect(hrtf_ctx.destination)
      hrtf_buf = hrtf_ctx.start_rendering
      # Right ear (ipsilateral) receives peak before Left ear (contralateral ITD delay) and louder (ILD)
      r_peak_idx = (0...128).max_by { |i| hrtf_buf.channel_data(1)[i].abs }
      l_peak_idx = (0...128).max_by { |i| hrtf_buf.channel_data(0)[i].abs }
      l_peak_idx.should be > r_peak_idx
      hrtf_buf.channel_data(1)[r_peak_idx].abs.should be > hrtf_buf.channel_data(0)[l_peak_idx].abs

      # AudioNode -> AudioListener.position_x modulation moves the listener!
      l_ctx = MelodyBay::OfflineAudioContext.new(2, 32, 48_000)
      l_src = MelodyBay::ConstantSourceNode.new(l_ctx, offset: 1.0_f32)
      l_src.start(0.0)
      # Move listener to x = +5 via ConstantSourceNode while sound is at x = 0 -> sound is to listener's LEFT!
      mover = MelodyBay::ConstantSourceNode.new(l_ctx, offset: 5.0_f32)
      mover.start(0.0)
      mover.connect(l_ctx.listener.position_x)
      lpanner = MelodyBay::PannerNode.new(l_ctx, position_x: 0.0_f32, position_z: 0.0_f32)
      l_src.connect(lpanner)
      lpanner.connect(l_ctx.destination)
      l_buf = l_ctx.start_rendering
      l_buf.channel_data(0)[0].should be > l_buf.channel_data(1)[0]
    end

    it "speaker-upmixes mono + stereo inputs into ChannelCountMode::Max nodes" do
      ctx = MelodyBay::OfflineAudioContext.new(2, 32, 8_000)
      mono = MelodyBay::ConstantSourceNode.new(ctx, offset: 0.4_f32)
      mono.start(0.0)

      stereo_buf = MelodyBay::AudioBuffer.from_stereo(8_000, Array.new(32, 0.2_f32), Array.new(32, 0.5_f32))
      stereo = MelodyBay::AudioBufferSourceNode.new(ctx, buffer: stereo_buf)
      stereo.start(0.0)

      gain = MelodyBay::GainNode.new(ctx, gain: 1.0_f32)
      mono.connect(gain)
      stereo.connect(gain)
      gain.connect(ctx.destination)

      buf = ctx.start_rendering
      # Mono 0.4 must upmix to BOTH L and R before summing with (0.2, 0.5) -> (0.6, 0.9)
      buf.channel_data(0)[4].should be_close(0.6_f32, 0.001_f32)
      buf.channel_data(1)[4].should be_close(0.9_f32, 0.001_f32)
    end

    it "implements W3C 4-channel true-stereo ConvolverNode with partitioned FFT" do
      ctx = MelodyBay::OfflineAudioContext.new(2, 512, 8_000)
      # Impulse on L = 1.0, R = 0.5 at frame 0
      in_l = Array.new(512, 0.0_f32)
      in_r = Array.new(512, 0.0_f32)
      in_l[0] = 1.0_f32
      in_r[0] = 0.5_f32
      src = MelodyBay::AudioBufferSourceNode.new(ctx, buffer: MelodyBay::AudioBuffer.from_stereo(8_000, in_l, in_r))
      src.start(0.0)

      # 300-sample IR (> 2 partitions of 128) testing W3C §1.19.1 ch0=L->L, ch1=R->R, ch2=L->R, ch3=R->L
      ir = MelodyBay::AudioBuffer.new(4, 300, 8_000)
      ir.channel_data(0)[0] = 1.0_f32   # L -> L at t=0
      ir.channel_data(1)[0] = 1.0_f32   # R -> R at t=0
      ir.channel_data(2)[200] = 0.5_f32 # L -> R at t=200 (2nd partition!)
      ir.channel_data(3)[200] = 0.4_f32 # R -> L at t=200 (2nd partition!)

      conv = MelodyBay::ConvolverNode.new(ctx, buffer: ir, disable_normalization: true)
      src.connect(conv)
      conv.connect(ctx.destination)
      buf = ctx.start_rendering

      buf.channel_data(0)[0].should be_close(1.0_f32, 0.001_f32)
      buf.channel_data(1)[0].should be_close(0.5_f32, 0.001_f32)
      # At frame 200: outL = inR(0.5) * H3(0.4) = 0.2; outR = inL(1.0) * H2(0.5) = 0.5
      buf.channel_data(0)[200].should be_close(0.2_f32, 0.002_f32)
      buf.channel_data(1)[200].should be_close(0.5_f32, 0.002_f32)
    end

    it "uses band-limited waveforms and supports negative OscillatorNode frequencies" do
      # Square wave at 3000 Hz at 8000 Hz SR (Nyquist = 4000 Hz): only fundamental 3000 Hz fits below Nyquist!
      ctx = MelodyBay::OfflineAudioContext.new(1, 256, 8_000)
      osc = MelodyBay::OscillatorNode.new(ctx, type: MelodyBay::Waveform::Square, frequency: 3_000.0_f32)
      osc.start(0.0)
      analyser = MelodyBay::AnalyserNode.new(ctx, fft_size: 256, smoothing_time_constant: 0.0_f32)
      osc.connect(analyser)
      analyser.connect(ctx.destination)
      ctx.start_rendering

      freq_data = Slice(Float32).new(analyser.frequency_bin_count, 0.0_f32)
      analyser.get_float_frequency_data(freq_data)
      # Bin 96 = 3000 Hz (~ -11.4 dB with Blackman window); aliased 3rd harmonic at bin 32 must be absent!
      freq_data[96].should be > -15.0_f32
      freq_data[32].should be < -40.0_f32

      # Negative frequency reverses waveform phase
      neg_ctx = MelodyBay::OfflineAudioContext.new(1, 64, 8_000)
      neg_osc = MelodyBay::OscillatorNode.new(neg_ctx, type: MelodyBay::Waveform::Sine, frequency: -1_000.0_f32)
      neg_osc.start(0.0)
      neg_osc.connect(neg_ctx.destination)
      neg_buf = neg_ctx.start_rendering
      # sin(-2*pi*1000/8000) = sin(-pi/4) < 0 at sample 1
      neg_buf.channel_data(0)[1].should be < -0.5_f32
    end

    it "rejects WaveShaperNode curves shorter than 2 samples" do
      ctx = MelodyBay::AudioContext.new(48_000)
      ws = ctx.create_wave_shaper
      expect_raises(MelodyBay::GraphError) { ws.curve = [0.5_f32] }
    end
  end

  describe "Lifecycle, OfflineAudioContext#suspend, AudioScheduledSourceNode, and disconnect overloads" do
    it "supports real mid-render OfflineAudioContext#suspend (callback and fiber) and on_complete" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 512, 8_000)
      src = MelodyBay::ConstantSourceNode.new(ctx, offset: 1.0_f32)
      src.start(0.0)
      gain = MelodyBay::GainNode.new(ctx, gain: 1.0_f32)
      src.connect(gain)
      gain.connect(ctx.destination)

      suspend_seen_time = -1.0
      completed_len = 0
      ctx.suspend(256.0 / 8_000.0) do |offline|
        suspend_seen_time = offline.current_time
        offline.state.suspended?.should be_true
        gain.gain.set_value(0.25_f32)
      end
      ctx.on_complete { |buf| completed_len = buf.length }

      buf = ctx.start_rendering
      suspend_seen_time.should be_close(256.0 / 8_000.0, 0.0001)
      completed_len.should eq(512)
      buf.channel_data(0)[10].should be_close(1.0_f32, 0.001_f32)
      buf.channel_data(0)[300].should be_close(0.25_f32, 0.001_f32)

      # Fiber-based suspend + resume
      fctx = MelodyBay::OfflineAudioContext.new(1, 256, 8_000)
      fsrc = MelodyBay::ConstantSourceNode.new(fctx, offset: 0.8_f32)
      fsrc.start(0.0)
      fgain = MelodyBay::GainNode.new(fctx, gain: 1.0_f32)
      fsrc.connect(fgain)
      fgain.connect(fctx.destination)
      paused_ch = fctx.suspend(128.0 / 8_000.0)
      spawn do
        paused_ch.receive
        fgain.gain.set_value(0.5_f32)
        fctx.resume
      end
      fbuf = fctx.start_rendering
      fbuf.channel_data(0)[0].should be_close(0.8_f32, 0.001_f32)
      fbuf.channel_data(0)[200].should be_close(0.4_f32, 0.001_f32)
    end

    it "fires on_ended on AudioScheduledSourceNode and supports disconnect overloads & channel setters" do
      ctx = MelodyBay::OfflineAudioContext.new(2, 256, 8_000)
      ended = false
      src = MelodyBay::ConstantSourceNode.new(ctx, offset: 0.6_f32)
      src.is_a?(MelodyBay::AudioScheduledSourceNode).should be_true
      src.on_ended { ended = true }
      src.start(0.0)
      src.stop(0.01)

      g1 = MelodyBay::GainNode.new(ctx, gain: 1.0_f32)
      g1.channel_count = 1
      g1.channel_count_mode = MelodyBay::ChannelCountMode::Explicit
      g1.channel_interpretation = MelodyBay::ChannelInterpretation::Discrete
      g1.channel_count.should eq(1)

      # AudioDestinationNode allows changing channel_count within 1..max_channel_count
      ctx.destination.channel_count = 1
      ctx.destination.channel_count = 2

      src.connect(g1)
      g1.connect(ctx.destination)
      ctx.start_rendering
      ended.should be_true

      # disconnect(destination) removes all connections to destination
      ctx2 = MelodyBay::AudioContext.new(8_000)
      splitter = MelodyBay::ChannelSplitterNode.new(ctx2, number_of_outputs: 2)
      merger = MelodyBay::ChannelMergerNode.new(ctx2, number_of_inputs: 2)
      splitter.connect(merger, 0, 0)
      splitter.connect(merger, 1, 1)
      ctx2.connections.size.should eq(2)
      splitter.disconnect(merger)
      ctx2.connections.should be_empty
    end

    it "syncs live AudioContext state, current_time, live graph mutations, silent sink, and render_capacity" do
      ctx = MelodyBay::AudioContext.new(48_000)
      states = [] of MelodyBay::ContextState
      ctx.on_state_change { |state| states << state }

      src = MelodyBay::ConstantSourceNode.new(ctx, offset: 0.5_f32)
      src.start(0.0)
      src.connect(ctx.destination)

      ctx.render_capacity.start(update_interval: 0.01)
      renderer = ctx.renderer(48_000)
      out_buf = Slice(Float32).new(256 * 2, 0.0_f32)

      renderer.render(out_buf, 48_000)
      out_buf[0].should be_close(0.5_f32, 0.001_f32)
      ctx.current_time.should be > 0.005
      ctx.output_timestamp.performance_time.should be >= 0.0
      ctx.render_capacity.quantum_count.should eq(2_i64)

      # Live graph mutation: connect a second source mid-stream!
      src2 = MelodyBay::ConstantSourceNode.new(ctx, offset: 0.25_f32)
      src2.start(0.0)
      src2.connect(ctx.destination)
      renderer.render(out_buf, 48_000)
      out_buf[0].should be_close(0.75_f32, 0.001_f32)

      # Suspended state outputs silence and pauses current_time
      t_before = ctx.current_time
      ctx.suspend
      renderer.render(out_buf, 48_000)
      out_buf[0].should eq(0.0_f32)
      ctx.current_time.should eq(t_before)

      # Silent sink (AudioSinkType::None) keeps graph running & advancing time, outputting silence
      ctx.resume
      sink_events = [] of MelodyBay::AudioSinkId
      ctx.on_sink_change { |sink| sink_events << sink }
      ctx.set_sink_id(MelodyBay::AudioSinkType::None)
      renderer.render(out_buf, 48_000)
      out_buf[0].should eq(0.0_f32)
      ctx.current_time.should be > t_before
      sink_events.size.should eq(1)

      ctx.interrupt
      ctx.state.interrupted?.should be_true
      ctx.close
      states.should eq([
        MelodyBay::ContextState::Suspended,
        MelodyBay::ContextState::Running,
        MelodyBay::ContextState::Interrupted,
        MelodyBay::ContextState::Closed,
      ])
    end
  end

  describe "Crystal, Garnet, and Kino adaptations" do
    it "decodes WAV via Kino::Audio in decode_audio_data and streams via StreamAudioSourceNode" do
      # Encode a 16-bit WAV via Kino::Audio
      pcm = Slice(Float32).new(1024 * 2) { |i| Math.sin(2.0 * Math::PI * 440.0 * (i // 2) / 48_000.0).to_f32 * 0.5_f32 }
      wav_bytes = Kino::Audio.encode(Kino::Audio::Format::WAV, pcm, sample_rate: 48_000, channels: 2)

      ctx = MelodyBay::AudioContext.new(48_000)
      decoded = ctx.decode_audio_data(wav_bytes)
      decoded.sample_rate.should eq(48_000)
      decoded.number_of_channels.should eq(2)
      decoded.length.should eq(1024)
      rms_of(decoded.channel_data(0)).should be > 0.25_f32

      # Stream the same WAV through StreamAudioSourceNode without decoding all into RAM
      offline = MelodyBay::OfflineAudioContext.new(2, 512, 48_000)
      stream_src = offline.create_stream_source(IO::Memory.new(wav_bytes, writeable: false))
      stream_src.play
      stream_src.connect(offline.destination)
      streamed = offline.start_rendering
      rms_of(streamed.channel_data(0)).should be > 0.25_f32
    end

    it "bridges Garnet::Audio::Capture, StreamAudioDestinationNode, and Garnet::Audio::Mixer" do
      # CaptureAudioSourceNode from headless Capture -> StreamAudioDestinationNode -> WAV encode
      capture = Garnet::Audio::Capture.headless(sample_rate: 48_000, channels: 1)
      capture.start
      injected = Slice(Float32).new(256, 0.35_f32)
      capture.inject(injected)

      offline = MelodyBay::OfflineAudioContext.new(1, 256, 48_000)
      cap_node = offline.create_capture_source(capture)
      stream_dst = offline.create_stream_destination(channels: 1)
      quanta_seen = 0
      stream_dst.on_quantum { |_buf| quanta_seen += 1 }
      cap_node.connect(stream_dst)
      cap_node.connect(offline.destination)

      buf = offline.start_rendering
      buf.channel_data(0)[10].should be_close(0.35_f32, 0.001_f32)
      quanta_seen.should eq(2)
      stream_dst.captured_frames.should eq(256_i64)
      stream_dst.read_buffer?.try(&.length).should eq(128)

      wav_out = IO::Memory.new
      stream_dst.encode(Kino::Audio::Format::WAV, wav_out)
      wav_out.size.should be > 44
      capture.close

      # AudioContext#connect_to(Garnet::Audio::Mixer) live integration
      mixer = Garnet::Audio::Mixer.new(sample_rate: 48_000)
      live_ctx = MelodyBay::AudioContext.new(48_000)
      csrc = MelodyBay::ConstantSourceNode.new(live_ctx, offset: 0.4_f32)
      csrc.start(0.0)
      csrc.connect(live_ctx.destination)

      voice = live_ctx.connect_to(mixer)
      mixer.active?(voice).should be_true
      mix_out = Slice(Float32).new(256 * 2, 0.0_f32)
      mixer.render(mix_out)
      mix_out[0].should be_close(0.4_f32, 0.01_f32)
      mixer.close
    end
  end
end
