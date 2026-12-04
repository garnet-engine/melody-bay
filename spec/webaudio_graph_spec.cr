require "./spec_helper"

class GainWorkletProcessor < MelodyBay::AudioWorkletProcessor
  getter quanta_processed : Int32 = 0

  def initialize(@max_quanta : Int32 = 100)
  end

  def process(
    inputs : Array(Array(Slice(Float32))),
    outputs : Array(Array(Slice(Float32))),
    parameters : Hash(String, Slice(Float32)),
  ) : Bool
    @quanta_processed += 1
    in_port = inputs.first?
    out_port = outputs.first?
    gain_vals = parameters["gain"]?

    if in_port && out_port
      out_port.each_with_index do |out_ch, ch_idx|
        in_ch = in_port[ch_idx]?
        next unless in_ch

        out_ch.size.times do |i|
          g = if gain_vals
                gain_vals.size == 1 ? gain_vals[0] : gain_vals[i]
              else
                1.0_f32
              end
          out_ch[i] = in_ch[i] * g
        end
      end
    end

    @quanta_processed < @max_quanta
  end
end

describe "MelodyBay WebAudio Graph" do
  describe "Waveform and PeriodicWave" do
    it "generates standard waveforms and normalized custom periodic waves" do
      MelodyBay::Waveform::Sine.sample_phase(0.25_f32).should be_close(1.0_f32, 0.0001_f32)
      MelodyBay::Waveform::Square.sample_phase(0.1_f32).should eq(1.0_f32)
      MelodyBay::Waveform::Square.sample_phase(0.6_f32).should eq(-1.0_f32)
      MelodyBay::Waveform::Sawtooth.sample_phase(0.5_f32).should be_close(0.0_f32, 0.0001_f32)
      MelodyBay::Waveform::Triangle.sample_phase(0.25_f32).should be_close(1.0_f32, 0.0001_f32)

      wave = MelodyBay::PeriodicWave.new([0.0_f32, 0.0_f32], [0.0_f32, 4.0_f32])
      custom = MelodyBay::Waveform::Custom.new(wave)
      custom.custom?.should be_true
      custom.sample_phase(0.25_f32).should be_close(1.0_f32, 0.001_f32)

      expect_raises(MelodyBay::GraphError) do
        MelodyBay::PeriodicWave.new([0.0_f32], [0.0_f32])
      end
    end
  end

  describe "AudioBuffer and Garnet::Audio::Sound bridge" do
    it "copies channel data and round-trips with Garnet::Audio::Sound" do
      buf = MelodyBay::AudioBuffer.new(2, 8, 48_000)
      buf.copy_to_channel([0.25_f32, 0.5_f32, -0.5_f32, 1.0_f32], 0, 2)
      buf.copy_to_channel([-0.25_f32, -0.75_f32], 1, 0)

      dest = Slice(Float32).new(4, 0.0_f32)
      buf.copy_from_channel(dest, 0, 2)
      dest[0].should be_close(0.25_f32, 0.0001_f32)
      dest[3].should be_close(1.0_f32, 0.0001_f32)

      sound = buf.to_sound
      sound.sample_rate.should eq(48_000)
      sound.frames.should eq(8)

      round_trip = MelodyBay::AudioBuffer.from_sound(sound)
      round_trip.channels.should eq(2)
      round_trip.length.should eq(8)
      round_trip.channel_data(0)[2].should be_close(0.25_f32, 0.0001_f32)
      round_trip.channel_data(1)[1].should be_close(-0.75_f32, 0.0001_f32)
    end
  end

  describe "AudioParam timeline automation" do
    it "evaluates set_value, linear ramp, exponential ramp, set_target, value_curve, and cancel_and_hold" do
      param = MelodyBay::AudioParam.new(0.0_f32)
      param.set_value_at_time(0.2_f32, 0.0)
      param.linear_ramp_to_value_at_time(1.0_f32, 1.0)
      param.value_at(0.5).should be_close(0.6_f32, 0.0001_f32)

      exp_param = MelodyBay::AudioParam.new(1.0_f32)
      exp_param.set_value_at_time(1.0_f32, 0.0)
      exp_param.exponential_ramp_to_value_at_time(4.0_f32, 1.0)
      exp_param.value_at(0.5).should be_close(2.0_f32, 0.001_f32)

      expect_raises(MelodyBay::GraphError) do
        exp_param.exponential_ramp_to_value_at_time(0.0_f32, 2.0)
      end

      target_param = MelodyBay::AudioParam.new(0.0_f32)
      target_param.set_target_at_time(1.0_f32, 0.0, 0.5)
      expected = (1.0 - Math.exp(-1.0)).to_f32
      target_param.value_at(0.5).should be_close(expected, 0.001_f32)

      curve_param = MelodyBay::AudioParam.new(0.0_f32)
      curve_param.set_value_curve_at_time([0.0_f32, 0.5_f32, 1.0_f32], 0.0, 1.0)
      curve_param.value_at(0.25).should be_close(0.25_f32, 0.0001_f32)
      curve_param.value_at(0.75).should be_close(0.75_f32, 0.0001_f32)

      hold_param = MelodyBay::AudioParam.new(0.0_f32)
      hold_param.set_value_at_time(0.0_f32, 0.0)
      hold_param.linear_ramp_to_value_at_time(1.0_f32, 1.0)
      hold_param.cancel_and_hold_at_time(0.5)
      hold_param.value_at(0.5).should be_close(0.5_f32, 0.0001_f32)
      hold_param.value_at(0.9).should be_close(0.5_f32, 0.0001_f32)

      cancel_param = MelodyBay::AudioParam.new(0.25_f32)
      cancel_param.set_value_at_time(0.9_f32, 0.5)
      cancel_param.cancel_scheduled_values(0.5)
      cancel_param.value_at(0.75).should be_close(0.25_f32, 0.0001_f32)
    end

    it "supports audio-rate modulation connected directly to an AudioParam" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 64, 8_000)
      carrier = ctx.create_constant_source(0.5_f32)
      carrier.start(0.0)
      lfo = ctx.create_constant_source(0.25_f32)
      lfo.start(0.0)
      gain = ctx.create_gain(0.5_f32)

      ctx.connect(carrier, gain)
      ctx.connect(lfo, gain.gain)
      ctx.connect(gain, ctx.destination)

      buf = ctx.start_rendering
      # gain = 0.5 + 0.25 = 0.75; carrier = 0.5 -> output = 0.375
      buf.channel_data(0)[10].should be_close(0.375_f32, 0.0001_f32)
    end
  end

  describe "Channel mixing rules" do
    it "applies Speakers and Discrete upmix/downmix rules" do
      stereo = MelodyBay::AudioBus.stereo(0.8_f32, 0.2_f32)
      mono_speakers = stereo.apply_channel_config(
        MelodyBay::ChannelConfig.new(1, MelodyBay::ChannelCountMode::Explicit, MelodyBay::ChannelInterpretation::Speakers)
      )
      mono_speakers.channel(0).should be_close(0.5_f32, 0.0001_f32)

      mono_discrete = stereo.apply_channel_config(
        MelodyBay::ChannelConfig.new(1, MelodyBay::ChannelCountMode::Explicit, MelodyBay::ChannelInterpretation::Discrete)
      )
      mono_discrete.channel(0).should be_close(0.8_f32, 0.0001_f32)

      quad = MelodyBay::AudioBus.from_channels([0.4_f32, 0.2_f32, 0.6_f32, 0.8_f32])
      down_stereo = quad.mix_speaker_layout(2)
      down_stereo.channel(0).should be_close(0.7_f32, 0.0001_f32)
      down_stereo.channel(1).should be_close(0.6_f32, 0.0001_f32)
    end
  end

  describe "Source nodes" do
    it "renders OscillatorNode, AudioBufferSourceNode, and SoundDataSourceNode" do
      ctx = MelodyBay::OfflineAudioContext.new(2, 480, 48_000)
      osc = ctx.create_oscillator(MelodyBay::Waveform::Sine)
      osc.frequency.set_value(1000.0_f32)
      osc.start(0.0)
      ctx.connect(osc, ctx.destination)

      sound = ctx.render_to_sound
      sound.frames.should eq(480)
      rms_of(sound.samples).should be > 0.5_f32

      # Feed that Garnet::Audio::Sound back into SoundDataSourceNode
      ctx2 = MelodyBay::OfflineAudioContext.new(2, 480, 48_000)
      sds = ctx2.create_sound_data_source(sound)
      sds.start(0.0)
      ctx2.connect(sds, ctx2.destination)
      buf2 = ctx2.start_rendering
      rms_of(buf2.channel_data(0)).should be > 0.5_f32

      # Looping AudioBufferSourceNode with offset and playback_rate
      sample_buf = MelodyBay::AudioBuffer.from_mono(8_000, [0.2_f32, 0.4_f32, 0.6_f32, 0.8_f32])
      ctx3 = MelodyBay::OfflineAudioContext.new(1, 16, 8_000)
      bs = ctx3.create_buffer_source
      bs.buffer = sample_buf
      bs.loop = true
      bs.start(0.0)
      ctx3.connect(bs, ctx3.destination)
      rendered = ctx3.start_rendering
      rendered.channel_data(0)[0].should be_close(0.2_f32, 0.001_f32)
      rendered.channel_data(0)[4].should be_close(0.2_f32, 0.001_f32)
    end
  end

  describe "Processing and Routing nodes" do
    it "filters with BiquadFilterNode and computes frequency response" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 2048, 48_000)
      low_osc = ctx.create_oscillator(MelodyBay::Waveform::Sine)
      low_osc.frequency.set_value(200.0_f32)
      low_osc.start(0.0)

      filter = ctx.create_biquad_filter(MelodyBay::BiquadFilterType::Lowpass)
      filter.frequency.set_value(1_000.0_f32)
      filter.q.set_value(0.707_f32)

      mags = Slice(Float32).new(2, 0.0_f32)
      phases = Slice(Float32).new(2, 0.0_f32)
      filter.get_frequency_response([100.0_f32, 10_000.0_f32], mags, phases)
      mags[0].should be > 0.9_f32
      mags[1].should be < 0.05_f32

      ctx.connect(low_osc, filter)
      ctx.connect(filter, ctx.destination)
      buf = ctx.start_rendering
      rms_of(buf.channel_data(0)).should be > 0.5_f32

      # Verify all 8 biquad filter types compute finite frequency responses
      MelodyBay::BiquadFilterType.each do |filter_type|
        test_ctx = MelodyBay::AudioContext.new(48_000)
        biquad = test_ctx.create_biquad_filter(filter_type)
        biquad.frequency.set_value(1_000.0_f32)
        biquad.gain.set_value(6.0_f32)
        test_mags = Slice(Float32).new(3, 0.0_f32)
        test_phases = Slice(Float32).new(3, 0.0_f32)
        biquad.get_frequency_response([100.0_f32, 1_000.0_f32, 10_000.0_f32], test_mags, test_phases)
        test_mags.all?(&.finite?).should be_true
        test_phases.all?(&.finite?).should be_true
      end
    end

    it "validates IIRFilterNode pole stability and computes frequency response" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 64, 48_000)
      expect_raises(MelodyBay::GraphError) do
        ctx.create_iir_filter([1.0_f32], [1.0_f32, -1.5_f32])
      end

      iir = ctx.create_iir_filter([0.5_f32, 0.5_f32], [1.0_f32, 0.0_f32])
      mags = Slice(Float32).new(2, 0.0_f32)
      phases = Slice(Float32).new(2, 0.0_f32)
      iir.get_frequency_response([0.0_f32, 24_000.0_f32], mags, phases)
      mags[0].should be_close(1.0_f32, 0.001_f32)
      mags[1].should be_close(0.0_f32, 0.001_f32)
    end

    it "rejects non-delay cycles and allows feedback loops containing a DelayNode" do
      ctx = MelodyBay::AudioContext.new(48_000)
      g1 = ctx.create_gain(0.5_f32)
      g2 = ctx.create_gain(0.5_f32)
      ctx.connect(g1, g2)
      expect_raises(MelodyBay::GraphError) do
        ctx.connect(g2, g1)
      end

      # Delay feedback loop should succeed and produce decaying echoes
      offline = MelodyBay::OfflineAudioContext.new(1, 512, 48_000)
      impulse_buf = MelodyBay::AudioBuffer.from_mono(48_000, [1.0_f32, 0.0_f32, 0.0_f32, 0.0_f32])
      src = offline.create_buffer_source
      src.buffer = impulse_buf
      src.start(0.0)

      delay = offline.create_delay(1.0)
      delay.delay_time.set_value(0.0_f32) # Clamped to 128 samples in cycle
      fb = offline.create_gain(0.5_f32)

      offline.connect(src, delay)
      offline.connect(delay, fb)
      offline.connect(fb, delay)
      offline.connect(delay, offline.destination)

      buf = offline.start_rendering
      data = buf.channel_data(0)
      # First echo at sample 128, second echo at sample 256 (0.5 amplitude)
      data[128].should be_close(1.0_f32, 0.01_f32)
      data[256].should be_close(0.5_f32, 0.05_f32)
    end

    it "processes DynamicsCompressorNode, WaveShaperNode, ConvolverNode, and StereoPannerNode" do
      # DynamicsCompressor
      comp_ctx = MelodyBay::OfflineAudioContext.new(1, 1024, 48_000)
      loud = comp_ctx.create_constant_source(0.9_f32)
      loud.start(0.0)
      comp = comp_ctx.create_dynamics_compressor
      comp.threshold.set_value(-24.0_f32)
      comp.ratio.set_value(12.0_f32)
      comp_ctx.connect(loud, comp)
      comp_ctx.connect(comp, comp_ctx.destination)
      comp_buf = comp_ctx.start_rendering
      comp.reduction.should be < -5.0_f32
      comp_buf.channel_data(0)[900].should be < 0.5_f32

      # WaveShaper with 2x oversample
      ws_ctx = MelodyBay::OfflineAudioContext.new(1, 16, 48_000)
      c = ws_ctx.create_constant_source(1.0_f32)
      c.start(0.0)
      ws = ws_ctx.create_wave_shaper
      ws.curve = [-0.5_f32, 0.0_f32, 0.5_f32]
      ws.oversample = MelodyBay::OversampleType::X2
      ws_ctx.connect(c, ws)
      ws_ctx.connect(ws, ws_ctx.destination)
      ws_buf = ws_ctx.start_rendering
      ws_buf.channel_data(0)[8].should be_close(0.5_f32, 0.001_f32)

      # Convolver with unnormalized 2-tap IR [1.0, 0.5]
      conv_ctx = MelodyBay::OfflineAudioContext.new(1, 8, 8_000)
      imp = MelodyBay::AudioBuffer.from_mono(8_000, [1.0_f32, 0.0_f32, 0.0_f32, 0.0_f32])
      ir = MelodyBay::AudioBuffer.from_mono(8_000, [1.0_f32, 0.5_f32])
      bs = conv_ctx.create_buffer_source
      bs.buffer = imp
      bs.start(0.0)
      conv = conv_ctx.create_convolver
      conv.normalize = false
      conv.buffer = ir
      conv_ctx.connect(bs, conv)
      conv_ctx.connect(conv, conv_ctx.destination)
      conv_buf = conv_ctx.start_rendering
      conv_buf.channel_data(0)[0].should be_close(1.0_f32, 0.001_f32)
      conv_buf.channel_data(0)[1].should be_close(0.5_f32, 0.001_f32)

      # StereoPanner hard right
      pan_ctx = MelodyBay::OfflineAudioContext.new(2, 16, 8_000)
      src = pan_ctx.create_constant_source(0.8_f32)
      src.start(0.0)
      panner = pan_ctx.create_stereo_panner(1.0_f32)
      pan_ctx.connect(src, panner)
      pan_ctx.connect(panner, pan_ctx.destination)
      pan_buf = pan_ctx.start_rendering
      pan_buf.channel_data(0)[0].should be_close(0.0_f32, 0.001_f32)
      pan_buf.channel_data(1)[0].should be_close(0.8_f32, 0.001_f32)
    end

    it "spatializes with 3D PannerNode + AudioListener distance and cone attenuation" do
      ctx = MelodyBay::OfflineAudioContext.new(2, 32, 48_000)
      src = ctx.create_constant_source(1.0_f32)
      src.start(0.0)
      panner = ctx.create_panner
      panner.distance_model = MelodyBay::DistanceModel::Inverse
      panner.ref_distance = 1.0_f32
      panner.rolloff_factor = 1.0_f32
      panner.set_position(3.0_f32, 0.0_f32, 0.0_f32)
      ctx.listener.set_position(0.0_f32, 0.0_f32, 0.0_f32)
      ctx.connect(src, panner)
      ctx.connect(panner, ctx.destination)

      buf = ctx.start_rendering
      # Source to the right (+x) at distance 3 -> right channel louder than left, attenuated < 1.0
      buf.channel_data(1)[0].should be > buf.channel_data(0)[0]
      buf.channel_data(1)[0].should be < 0.5_f32

      # Directional cone attenuation when listener is behind source orientation
      cone_ctx = MelodyBay::OfflineAudioContext.new(2, 16, 48_000)
      cone_src = cone_ctx.create_constant_source(1.0_f32)
      cone_src.start(0.0)
      cone_panner = cone_ctx.create_panner
      cone_panner.distance_model = MelodyBay::DistanceModel::Linear
      cone_panner.set_position(0.0_f32, 0.0_f32, -1.0_f32)
      cone_panner.set_orientation(0.0_f32, 0.0_f32, -1.0_f32) # Pointing away from listener at origin
      cone_panner.cone_inner_angle = 60.0_f32
      cone_panner.cone_outer_angle = 120.0_f32
      cone_panner.cone_outer_gain = 0.25_f32
      cone_ctx.connect(cone_src, cone_panner)
      cone_ctx.connect(cone_panner, cone_ctx.destination)
      cone_buf = cone_ctx.start_rendering
      cone_buf.channel_data(0)[0].should be < 0.3_f32

      expect_raises(MelodyBay::GraphError) do
        cone_panner.panning_model = MelodyBay::PanningModel::Hrtf
      end
    end

    it "analyzes sine wave frequency bin with AnalyserNode FFT" do
      sr = 8_000
      fft_size = 256
      target_bin = 16
      freq = target_bin.to_f32 * sr.to_f32 / fft_size.to_f32 # 500 Hz

      ctx = MelodyBay::OfflineAudioContext.new(1, fft_size, sr)
      osc = ctx.create_oscillator(MelodyBay::Waveform::Sine)
      osc.frequency.set_value(freq)
      osc.start(0.0)
      analyser = ctx.create_analyser(fft_size)
      analyser.smoothing_time_constant = 0.0_f32
      ctx.connect(osc, analyser)
      ctx.connect(analyser, ctx.destination)
      ctx.start_rendering

      freq_data = Slice(Float32).new(analyser.frequency_bin_count, 0.0_f32)
      analyser.get_float_frequency_data(freq_data)
      peak_bin = (0...freq_data.size).max_by { |i| freq_data[i] }
      peak_bin.should eq(target_bin)

      byte_freq = Slice(UInt8).new(analyser.frequency_bin_count, 0_u8)
      analyser.get_byte_frequency_data(byte_freq)
      byte_freq[target_bin].should be > 150_u8
    end

    it "splits and merges channels with ChannelSplitterNode and ChannelMergerNode" do
      ctx = MelodyBay::OfflineAudioContext.new(2, 16, 8_000)
      left = ctx.create_constant_source(0.25_f32)
      left.start(0.0)
      right = ctx.create_constant_source(0.75_f32)
      right.start(0.0)

      merger = ctx.create_channel_merger(2)
      splitter = ctx.create_channel_splitter(2)
      swapped = ctx.create_channel_merger(2)

      ctx.connect(left, merger, output: 0, input: 0)
      ctx.connect(right, merger, output: 0, input: 1)
      ctx.connect(merger, splitter)
      # Swap L and R
      ctx.connect(splitter, swapped, output: 1, input: 0)
      ctx.connect(splitter, swapped, output: 0, input: 1)
      ctx.connect(swapped, ctx.destination)

      buf = ctx.start_rendering
      buf.channel_data(0)[0].should be_close(0.75_f32, 0.0001_f32)
      buf.channel_data(1)[0].should be_close(0.25_f32, 0.0001_f32)
    end

    it "executes custom 128-sample AudioWorkletNode with parameters" do
      ctx = MelodyBay::OfflineAudioContext.new(1, 256, 8_000)
      src = ctx.create_constant_source(0.8_f32)
      src.start(0.0)

      processor = GainWorkletProcessor.new(max_quanta: 1)
      opts = MelodyBay::AudioWorkletNodeOptions.new(
        number_of_inputs: 1,
        number_of_outputs: 1,
        parameter_descriptors: [
          MelodyBay::AudioWorkletParameterDescriptor.new("gain", 0.5_f32, 0.0_f32, 2.0_f32, MelodyBay::AutomationRate::KRate),
        ]
      )
      worklet = ctx.create_audio_worklet_node(processor, opts)
      ctx.connect(src, worklet)
      ctx.connect(worklet, ctx.destination)

      buf = ctx.start_rendering
      processor.quanta_processed.should eq(1)
      buf.channel_data(0)[0].should be_close(0.4_f32, 0.0001_f32)
      buf.channel_data(0)[127].should be_close(0.4_f32, 0.0001_f32)
      # Second quantum silent because processor returned false after 1st quantum
      buf.channel_data(0)[128].should be_close(0.0_f32, 0.0001_f32)
    end

    it "streams live audio via AudioContext#renderer and GarnetSoundSource" do
      ctx = MelodyBay::AudioContext.new(48_000)
      src = ctx.create_constant_source(0.5_f32)
      src.start(0.0)
      ctx.connect(src, ctx.destination)

      renderer = ctx.renderer(48_000)
      bridge = MelodyBay::GarnetSoundSource.new(renderer)
      output = Slice(Float32).new(256 * 2, 0.0_f32)
      frames = bridge.render(output, 48_000)
      frames.should eq(256)
      bridge.finished?.should be_false
      output[0].should be_close(0.5_f32, 0.0001_f32)
      output[1].should be_close(0.5_f32, 0.0001_f32)
    end
  end
end
