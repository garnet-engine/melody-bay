require "garnet-audio"

module MelodyBay
  VERSION              = "0.1.0"
  RENDER_QUANTUM_SIZE  =           128
  DETUNE_NOMINAL_LIMIT = 153_600.0_f32
  BIQUAD_GAIN_MAX      =    1541.0_f32
  TAU                  = 2.0 * Math::PI
  TAU_F32              = (2.0 * Math::PI).to_f32
  FRAC_PI_2            = (Math::PI / 2.0).to_f32
  FRAC_PI_4            = (Math::PI / 4.0).to_f32

  # Base error class for all MelodyBay errors.
  class Error < Garnet::Error
  end

  # Raised when a WebAudio graph operation, node configuration, or parameter
  # automation violates WebAudio constraints.
  class GraphError < Error
    enum Kind
      UnknownNode
      UnknownParam
      WrongContext
      InvalidChannel
      InvalidChannelCount
      InvalidAudioBuffer
      InvalidNodeLabel
      InvalidConnectionIndex
      InvalidFrequencyResponse
      InvalidIIRFilter
      InvalidPeriodicWave
      InvalidWaveShaperCurve
      InvalidConvolverBuffer
      InvalidAnalyserConfig
      InvalidDelayTime
      InvalidPannerConfig
      UnsupportedPanningModel
      InvalidLoopRange
      InvalidAudioWorkletOptions
      Cycle
      ContextClosed
      InvalidState
      NegativeTime
      SourceAlreadyStarted
      SourceNotStarted
      SourceAlreadyStopped
      StopBeforeStart
      InvalidAutomationValue
      InvalidAutomationRate
      ExternalSound
    end

    MESSAGES = {
      Kind::UnknownNode                => "unknown graph node",
      Kind::UnknownParam               => "unknown graph parameter",
      Kind::WrongContext               => "node belongs to a different audio context",
      Kind::InvalidChannel             => "invalid audio buffer channel",
      Kind::InvalidChannelCount        => "invalid audio node channel count",
      Kind::InvalidAudioBuffer         => "invalid audio buffer arguments",
      Kind::InvalidNodeLabel           => "invalid audio node label",
      Kind::InvalidConnectionIndex     => "invalid audio connection index",
      Kind::InvalidFrequencyResponse   => "invalid frequency response buffer lengths",
      Kind::InvalidIIRFilter           => "invalid IIR filter coefficients",
      Kind::InvalidPeriodicWave        => "invalid periodic wave coefficients",
      Kind::InvalidWaveShaperCurve     => "invalid wave shaper curve",
      Kind::InvalidConvolverBuffer     => "invalid convolver buffer",
      Kind::InvalidAnalyserConfig      => "invalid analyser configuration",
      Kind::InvalidDelayTime           => "invalid delay max delay time",
      Kind::InvalidPannerConfig        => "invalid panner configuration",
      Kind::UnsupportedPanningModel    => "unsupported panning model: HRTF is not implemented",
      Kind::InvalidLoopRange           => "invalid audio buffer source loop range",
      Kind::InvalidAudioWorkletOptions => "invalid audio worklet options",
      Kind::Cycle                      => "graph connection would create a cycle",
      Kind::ContextClosed              => "audio context is closed",
      Kind::InvalidState               => "invalid audio context state",
      Kind::NegativeTime               => "scheduled source time cannot be negative",
      Kind::SourceAlreadyStarted       => "source node was already started",
      Kind::SourceNotStarted           => "source node has not been started",
      Kind::SourceAlreadyStopped       => "source node was already stopped",
      Kind::StopBeforeStart            => "source stop time is before start time",
      Kind::InvalidAutomationValue     => "invalid audio parameter automation value",
      Kind::InvalidAutomationRate      => "invalid audio parameter automation rate",
      Kind::ExternalSound              => "external sound source failed",
    }

    getter kind : Kind

    def initialize(@kind : Kind, message : String? = nil)
      super(message || MESSAGES.fetch(@kind, "graph error"))
    end
  end

  # Raised when validating a `TimedSequence` finds invalid automation targets,
  # times, values, or durations.
  class SequencerValidationError < Error
    enum Kind
      InvalidAutomationTarget
      InvalidAutomationTime
      InvalidAutomationValue
      InvalidAutomationDuration
    end

    getter kind : Kind
    getter track_id : TrackId
    getter target : String

    def initialize(@kind : Kind, @track_id : TrackId, @target : String, message : String)
      super(message)
    end
  end

  # Raised when importing MIDI, MOD, or XM song data fails.
  class ImportError < Error
    enum Kind
      InvalidFormat
      UnsupportedFormatFeature
      MalformedTiming
      MalformedSampleData
      ParserFailure
    end

    getter kind : Kind

    def initialize(@kind : Kind, message : String)
      super(message)
    end
  end
end

require "./melody-bay/webaudio/types"
require "./melody-bay/webaudio/periodic_wave"
require "./melody-bay/webaudio/audio_bus"
require "./melody-bay/webaudio/audio_buffer"
require "./melody-bay/webaudio/audio_param"
require "./melody-bay/webaudio/dsp"
require "./melody-bay/webaudio/worklet"
require "./melody-bay/webaudio/nodes"
require "./melody-bay/webaudio/stream_nodes"
require "./melody-bay/webaudio/context"
require "./melody-bay/webaudio/node_constructors"
require "./melody-bay/render/compiled_graph"
require "./melody-bay/render/audio_renderer"
require "./melody-bay/sequencer/automation_targets"
require "./melody-bay/sequencer/models"
require "./melody-bay/import/types"
require "./melody-bay/import/midi"
require "./melody-bay/import/tracker_effects"
require "./melody-bay/import/mod"
require "./melody-bay/import/xm"
require "./melody-bay/garnet_bridge"
