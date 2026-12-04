module MelodyBay
  # Standard and custom oscillator waveforms.
  struct Waveform
    enum Kind
      Sine
      Square
      Sawtooth
      Triangle
      Custom
    end

    getter kind : Kind
    getter periodic_wave : PeriodicWave?

    def initialize(@kind : Kind, @periodic_wave : PeriodicWave? = nil)
    end

    Sine     = new(Kind::Sine)
    Square   = new(Kind::Square)
    Sawtooth = new(Kind::Sawtooth)
    Triangle = new(Kind::Triangle)

    def self.custom(wave : PeriodicWave) : self
      new(Kind::Custom, wave)
    end

    struct Custom
      def self.new(wave : PeriodicWave) : Waveform
        Waveform.custom(wave)
      end
    end

    def sine? : Bool
      @kind.sine?
    end

    def square? : Bool
      @kind.square?
    end

    def sawtooth? : Bool
      @kind.sawtooth?
    end

    def triangle? : Bool
      @kind.triangle?
    end

    def custom? : Bool
      @kind.custom?
    end

    def sample_phase(phase : Float32) : Float32
      wrapped = phase - phase.floor
      case @kind
      when .sine?
        Math.sin(wrapped * TAU_F32)
      when .square?
        wrapped < 0.5_f32 ? 1.0_f32 : -1.0_f32
      when .sawtooth?
        wrapped * 2.0_f32 - 1.0_f32
      when .triangle?
        1.0_f32 - (wrapped * 4.0_f32 - 1.0_f32).abs.to_f32
      when .custom?
        if wave = @periodic_wave
          wave.sample_phase(wrapped)
        else
          0.0_f32
        end
      else
        0.0_f32
      end
    end

    # W3C WebAudio §1.27 band-limited waveform evaluation using Fourier-series
    # `PeriodicWave` mipmap tables for `square`, `sawtooth`, `triangle`, and `custom`.
    def sample_band_limited(phase : Float32, frequency : Float32, sample_rate : Float64) : Float32
      wrapped = phase - phase.floor
      case @kind
      when .sine?
        Math.sin(wrapped * TAU_F32)
      when .square?
        PeriodicWave.standard_square.sample_phase(wrapped, frequency, sample_rate)
      when .sawtooth?
        PeriodicWave.standard_sawtooth.sample_phase(wrapped, frequency, sample_rate)
      when .triangle?
        PeriodicWave.standard_triangle.sample_phase(wrapped, frequency, sample_rate)
      when .custom?
        if wave = @periodic_wave
          wave.sample_phase(wrapped, frequency, sample_rate)
        else
          0.0_f32
        end
      else
        0.0_f32
      end
    end
  end

  enum BiquadFilterType
    Lowpass
    Highpass
    Bandpass
    Lowshelf
    Highshelf
    Peaking
    Notch
    Allpass
  end

  enum AutomationRate
    ARate
    KRate
  end

  enum ChannelCountMode
    Max
    ClampedMax
    Explicit
  end

  enum ChannelInterpretation
    Speakers
    Discrete
  end

  enum OversampleType
    None
    X2
    X4
  end

  alias Oversample = OversampleType

  enum PanningModel
    EqualPower
    Hrtf
  end

  enum DistanceModel
    Linear
    Inverse
    Exponential
  end

  enum ContextState
    Suspended
    Running
    Closed
    Interrupted
  end

  enum AudioContextLatencyCategory
    Interactive
    Balanced
    Playback
  end

  enum AudioSinkType
    Default
    None
  end

  # Represents a target output device for `AudioContext#set_sink_id`:
  # either a `Garnet::Audio::DeviceId`, `Garnet::Audio::DeviceInfo`, a device
  # name string, or `AudioSinkType::Default` / `AudioSinkType::None` (silent).
  alias AudioSinkId = AudioSinkType | Garnet::Audio::DeviceId | Garnet::Audio::DeviceInfo | String

  struct AudioContextOptions
    getter sample_rate : Int32?
    getter latency_hint : AudioContextLatencyCategory | Float64
    getter sink_id : AudioSinkId
    getter channels : Int32

    def initialize(
      @sample_rate : Int32? = nil,
      @latency_hint : AudioContextLatencyCategory | Float64 = AudioContextLatencyCategory::Interactive,
      @sink_id : AudioSinkId = AudioSinkType::Default,
      @channels : Int32 = 2,
    )
    end
  end

  struct AudioRenderCapacityEvent
    getter timestamp : Float64
    getter average_load : Float64
    getter peak_load : Float64
    getter underrun_ratio : Float64

    def initialize(
      @timestamp : Float64,
      @average_load : Float64,
      @peak_load : Float64,
      @underrun_ratio : Float64,
    )
    end
  end

  # Crystal equivalent of `AudioWorkletGlobalScope` timing properties passed into
  # `AudioWorkletProcessor#process`.
  struct WorkletScope
    getter current_frame : Int64
    getter current_time : Float64
    getter sample_rate : Int32

    def initialize(@current_frame : Int64, @current_time : Float64, @sample_rate : Int32)
    end
  end

  alias OfflineAudioContextState = ContextState

  struct ChannelConfig
    getter channel_count : Int32
    getter channel_count_mode : ChannelCountMode
    getter channel_interpretation : ChannelInterpretation

    def initialize(
      @channel_count : Int32 = 2,
      @channel_count_mode : ChannelCountMode = ChannelCountMode::Max,
      @channel_interpretation : ChannelInterpretation = ChannelInterpretation::Speakers,
    )
    end
  end

  struct AudioNodeInfo
    getter number_of_inputs : Int32
    getter number_of_outputs : Int32
    getter channel_count : Int32
    getter channel_count_mode : ChannelCountMode
    getter channel_interpretation : ChannelInterpretation

    def initialize(
      @number_of_inputs : Int32,
      @number_of_outputs : Int32,
      @channel_count : Int32,
      @channel_count_mode : ChannelCountMode,
      @channel_interpretation : ChannelInterpretation,
    )
    end
  end

  struct AudioTimestamp
    getter context_time : Float64
    getter performance_time : Float64

    def initialize(@context_time : Float64, @performance_time : Float64)
    end
  end

  # Parameter identifier within an AudioContext graph.
  struct ParamId
    LISTENER_NODE_ID = -1

    getter node_id : Int32
    getter key : String

    def initialize(@node_id : Int32, @key : String)
    end
  end
end
