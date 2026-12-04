module MelodyBay
  # Union covering both live `AudioContext` and deterministic `OfflineAudioContext`
  # so direct W3C node constructors (`GainNode.new(ctx, ...)`, etc.) work on either.
  alias BaseAudioContext = AudioContext | OfflineAudioContext

  def self.unwrap_context(context : BaseAudioContext) : AudioContext
    context.is_a?(OfflineAudioContext) ? context.graph : context
  end

  # W3C WebAudio direct constructor overloads (`Node.new(context, **options)`)
  # alongside `context.create_*` factory methods.

  class GainNode
    def self.new(
      context : BaseAudioContext,
      *,
      gain : Float32 = 1.0_f32,
      channel_count : Int32? = nil,
      channel_count_mode : ChannelCountMode? = nil,
      channel_interpretation : ChannelInterpretation? = nil,
    ) : GainNode
      node = MelodyBay.unwrap_context(context).create_gain(gain)
      MelodyBay.apply_optional_channel_config(node, channel_count, channel_count_mode, channel_interpretation)
      node
    end
  end

  class OscillatorNode
    def self.new(
      context : BaseAudioContext,
      *,
      type : Waveform = Waveform::Sine,
      frequency : Float32 = 440.0_f32,
      detune : Float32 = 0.0_f32,
      periodic_wave : PeriodicWave? = nil,
    ) : OscillatorNode
      wave = periodic_wave ? Waveform.custom(periodic_wave) : type
      node = MelodyBay.unwrap_context(context).create_oscillator(wave)
      node.frequency.set_value(frequency) if frequency != 440.0_f32
      node.detune.set_value(detune) if detune != 0.0_f32
      node
    end
  end

  class ConstantSourceNode
    def self.new(context : BaseAudioContext, *, offset : Float32 = 1.0_f32) : ConstantSourceNode
      MelodyBay.unwrap_context(context).create_constant_source(offset)
    end
  end

  class AudioBufferSourceNode
    def self.new(
      context : BaseAudioContext,
      *,
      buffer : AudioBuffer? = nil,
      detune : Float32 = 0.0_f32,
      loop : Bool = false,
      loop_start : Float64 = 0.0,
      loop_end : Float64 = 0.0,
      playback_rate : Float32 = 1.0_f32,
    ) : AudioBufferSourceNode
      node = MelodyBay.unwrap_context(context).create_buffer_source
      node.buffer = buffer if buffer
      node.detune.set_value(detune) if detune != 0.0_f32
      node.loop = loop
      node.loop_start = loop_start if loop_start != 0.0
      node.loop_end = loop_end if loop_end != 0.0
      node.playback_rate.set_value(playback_rate) if playback_rate != 1.0_f32
      node
    end
  end

  class BiquadFilterNode
    def self.new(
      context : BaseAudioContext,
      *,
      type : BiquadFilterType = BiquadFilterType::Lowpass,
      frequency : Float32 = 350.0_f32,
      detune : Float32 = 0.0_f32,
      q : Float32 = 1.0_f32,
      gain : Float32 = 0.0_f32,
    ) : BiquadFilterNode
      node = MelodyBay.unwrap_context(context).create_biquad_filter(type)
      node.frequency.set_value(frequency) if frequency != 350.0_f32
      node.detune.set_value(detune) if detune != 0.0_f32
      node.q.set_value(q) if q != 1.0_f32
      node.gain.set_value(gain) if gain != 0.0_f32
      node
    end
  end

  class IIRFilterNode
    def self.new(
      context : BaseAudioContext,
      *,
      feedforward : Indexable(Float32),
      feedback : Indexable(Float32),
    ) : IIRFilterNode
      MelodyBay.unwrap_context(context).create_iir_filter(feedforward, feedback)
    end
  end

  class DelayNode
    def self.new(
      context : BaseAudioContext,
      *,
      max_delay_time : Float64 = 1.0,
      delay_time : Float32 = 0.0_f32,
    ) : DelayNode
      node = MelodyBay.unwrap_context(context).create_delay(max_delay_time)
      node.delay_time.set_value(delay_time) if delay_time != 0.0_f32
      node
    end
  end

  class DynamicsCompressorNode
    def self.new(
      context : BaseAudioContext,
      *,
      threshold : Float32 = -24.0_f32,
      knee : Float32 = 30.0_f32,
      ratio : Float32 = 12.0_f32,
      attack : Float32 = 0.003_f32,
      release : Float32 = 0.25_f32,
    ) : DynamicsCompressorNode
      node = MelodyBay.unwrap_context(context).create_dynamics_compressor
      node.threshold.set_value(threshold) if threshold != -24.0_f32
      node.knee.set_value(knee) if knee != 30.0_f32
      node.ratio.set_value(ratio) if ratio != 12.0_f32
      node.attack.set_value(attack) if attack != 0.003_f32
      node.release.set_value(release) if release != 0.25_f32
      node
    end
  end

  class WaveShaperNode
    def self.new(
      context : BaseAudioContext,
      *,
      curve : Indexable(Float32)? = nil,
      oversample : OversampleType = OversampleType::None,
    ) : WaveShaperNode
      node = MelodyBay.unwrap_context(context).create_wave_shaper
      node.curve = curve if curve
      node.oversample = oversample
      node
    end
  end

  class ConvolverNode
    def self.new(
      context : BaseAudioContext,
      *,
      buffer : AudioBuffer? = nil,
      disable_normalization : Bool = false,
    ) : ConvolverNode
      node = MelodyBay.unwrap_context(context).create_convolver
      node.normalize = !disable_normalization
      node.buffer = buffer if buffer
      node
    end
  end

  class StereoPannerNode
    def self.new(context : BaseAudioContext, *, pan : Float32 = 0.0_f32) : StereoPannerNode
      MelodyBay.unwrap_context(context).create_stereo_panner(pan)
    end
  end

  class PannerNode
    def self.new(
      context : BaseAudioContext,
      *,
      panning_model : PanningModel = PanningModel::EqualPower,
      distance_model : DistanceModel = DistanceModel::Inverse,
      position_x : Float32 = 0.0_f32,
      position_y : Float32 = 0.0_f32,
      position_z : Float32 = 0.0_f32,
      orientation_x : Float32 = 1.0_f32,
      orientation_y : Float32 = 0.0_f32,
      orientation_z : Float32 = 0.0_f32,
      ref_distance : Float32 = 1.0_f32,
      max_distance : Float32 = 10_000.0_f32,
      rolloff_factor : Float32 = 1.0_f32,
      cone_inner_angle : Float32 = 360.0_f32,
      cone_outer_angle : Float32 = 360.0_f32,
      cone_outer_gain : Float32 = 0.0_f32,
    ) : PannerNode
      node = MelodyBay.unwrap_context(context).create_panner
      node.distance_model = distance_model
      node.ref_distance = ref_distance
      node.max_distance = max_distance
      node.rolloff_factor = rolloff_factor
      node.cone_inner_angle = cone_inner_angle
      node.cone_outer_angle = cone_outer_angle
      node.cone_outer_gain = cone_outer_gain
      node.set_position(position_x, position_y, position_z)
      node.set_orientation(orientation_x, orientation_y, orientation_z)
      node.panning_model = panning_model
      node
    end
  end

  class AnalyserNode
    def self.new(
      context : BaseAudioContext,
      *,
      fft_size : Int32 = 2048,
      min_decibels : Float32 = -100.0_f32,
      max_decibels : Float32 = -30.0_f32,
      smoothing_time_constant : Float32 = 0.8_f32,
    ) : AnalyserNode
      node = MelodyBay.unwrap_context(context).create_analyser(fft_size)
      node.max_decibels = max_decibels if max_decibels != -30.0_f32
      node.min_decibels = min_decibels if min_decibels != -100.0_f32
      node.smoothing_time_constant = smoothing_time_constant
      node
    end
  end

  class ChannelSplitterNode
    def self.new(context : BaseAudioContext, *, number_of_outputs : Int32 = 6) : ChannelSplitterNode
      MelodyBay.unwrap_context(context).create_channel_splitter(number_of_outputs)
    end
  end

  class ChannelMergerNode
    def self.new(context : BaseAudioContext, *, number_of_inputs : Int32 = 6) : ChannelMergerNode
      MelodyBay.unwrap_context(context).create_channel_merger(number_of_inputs)
    end
  end

  class AudioWorkletNode
    def self.new(
      context : BaseAudioContext,
      name : String,
      options : AudioWorkletNodeOptions = AudioWorkletNodeOptions.new,
    ) : AudioWorkletNode
      MelodyBay.unwrap_context(context).create_audio_worklet_node(name, options)
    end

    def self.new(
      context : BaseAudioContext,
      processor : AudioWorkletProcessor,
      options : AudioWorkletNodeOptions = AudioWorkletNodeOptions.new,
    ) : AudioWorkletNode
      MelodyBay.unwrap_context(context).create_audio_worklet_node(processor, options)
    end
  end

  def self.apply_optional_channel_config(
    node : AudioNode,
    channel_count : Int32?,
    channel_count_mode : ChannelCountMode?,
    channel_interpretation : ChannelInterpretation?,
  ) : Nil
    return unless channel_count || channel_count_mode || channel_interpretation

    node.set_channel_config(
      channel_count || node.channel_count,
      channel_count_mode || node.channel_count_mode,
      channel_interpretation || node.channel_interpretation
    )
  end
end
