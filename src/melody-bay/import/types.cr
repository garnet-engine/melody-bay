module MelodyBay
  enum ImportedFormat
    Midi
    Mod
    Xm
  end

  enum ImportWarningKind
    UnsupportedEvent
    UnsupportedEffect
    ApproximatedTiming
    UnsupportedSampleEncoding
    InvalidMetadata
    DroppedControllerOrAutomation
  end

  struct ImportWarning
    getter kind : ImportWarningKind
    getter format : ImportedFormat?
    getter detail : String
    getter message : String

    def initialize(
      @kind : ImportWarningKind,
      @message : String,
      @format : ImportedFormat? = nil,
      @detail : String = "",
    )
    end

    def self.invalid_metadata(message : String) : self
      new(ImportWarningKind::InvalidMetadata, message)
    end

    def self.unsupported_event(format : ImportedFormat, event : String) : self
      new(ImportWarningKind::UnsupportedEvent, "unsupported #{format} event #{event}", format, event)
    end

    def self.unsupported_effect(format : ImportedFormat, effect : String) : self
      new(ImportWarningKind::UnsupportedEffect, "unsupported #{format} effect #{effect}", format, effect)
    end

    def self.approximated_timing(format : ImportedFormat, detail : String) : self
      new(ImportWarningKind::ApproximatedTiming, detail, format, detail)
    end

    def self.dropped_controller(format : ImportedFormat, controller : String) : self
      new(
        ImportWarningKind::DroppedControllerOrAutomation,
        "dropped #{format} controller or automation #{controller}",
        format,
        controller
      )
    end
  end

  # Result of importing a MIDI, MOD, or XM file.
  class ImportedSong
    getter sequence : IndexedSequence
    getter source_format : ImportedFormat
    getter metadata : SequenceMetadata
    getter warnings : Array(ImportWarning)

    def initialize(
      @sequence : IndexedSequence,
      @source_format : ImportedFormat,
      @metadata : SequenceMetadata,
      @warnings : Array(ImportWarning),
    )
    end
  end

  alias ImportedSequence = ImportedSong

  def self.import_midi(bytes : Bytes) : ImportedSong
    MidiImport.from_bytes(bytes)
  end

  def self.import_midi(io : IO) : ImportedSong
    MidiImport.from_io(io)
  end

  def self.import_mod(bytes : Bytes) : ImportedSong
    ModImport.from_bytes(bytes)
  end

  def self.import_mod(io : IO) : ImportedSong
    ModImport.from_io(io)
  end

  def self.import_xm(bytes : Bytes) : ImportedSong
    XmImport.from_bytes(bytes)
  end

  def self.import_xm(io : IO) : ImportedSong
    XmImport.from_io(io)
  end

  # General MIDI melodic instrument voice synthesized as a WebAudio graph.
  def self.gm_instrument(program : UInt8) : Instrument
    return gm_piano_graph_instrument(program) if program <= 15_u8

    graph = AudioContext.new
    waveform = case program
               when 16_u8..23_u8, 80_u8..103_u8 then Waveform::Square
               when 24_u8..39_u8                then Waveform::Sawtooth
               when 40_u8..55_u8                then Waveform::Triangle
               else                                  Waveform::Sine
               end
    osc = graph.create_oscillator(waveform)
    osc.frequency.set_value(440.0_f32)

    gain = graph.create_gain
    graph.label_node(gain, "output")
    gain.gain.set_value_at_time(0.0_f32, 0.0)
    configure_gm_envelope(gain, program)

    panner = graph.create_stereo_panner
    filter = graph.create_biquad_filter
    cutoff = case program
             when 32_u8..39_u8 then 900.0_f32
             when 40_u8..55_u8 then 2_400.0_f32
             when 56_u8..63_u8 then 3_200.0_f32
             else                   1_800.0_f32
             end
    filter.frequency.set_value(cutoff)

    graph.connect(osc, filter)
    graph.connect(filter, gain)
    graph.connect(gain, panner)
    graph.connect(panner, graph.destination)
    Instrument.graph(graph, Note.from_midi(69))
  end

  # General MIDI percussion voice synthesized as a WebAudio graph.
  def self.gm_drum(note : UInt8) : Instrument
    graph = AudioContext.new
    waveform = case note
               when 35_u8, 36_u8, 41_u8, 43_u8, 45_u8        then Waveform::Sine
               when 38_u8, 40_u8                             then Waveform::Triangle
               when 42_u8, 44_u8, 46_u8, 49_u8, 51_u8, 57_u8 then Waveform::Square
               else                                               Waveform::Sawtooth
               end
    osc = graph.create_oscillator(waveform)
    freq = case note
           when 35_u8, 36_u8        then 80.0_f32
           when 38_u8, 40_u8        then 180.0_f32
           when 42_u8, 44_u8, 46_u8 then 7_000.0_f32
           else                          440.0_f32
           end
    osc.frequency.set_value(freq)

    gain = graph.create_gain
    graph.label_node(gain, "output")
    gain.gain.set_value_at_time(0.0_f32, 0.0)
    gain.gain.linear_ramp_to_value_at_time(0.45_f32, 0.003)
    gain.gain.linear_ramp_to_value_at_time(0.0_f32, 0.16)

    graph.connect(osc, gain)
    graph.connect(gain, graph.destination)
    Instrument.graph(graph, Note.from_midi(note))
  end

  private def self.gm_piano_graph_instrument(program : UInt8) : Instrument
    peak = program >= 8_u8 ? 0.10_f32 : 0.13_f32
    graph = AudioContext.new
    osc = graph.create_oscillator(program >= 8_u8 ? Waveform::Triangle : Waveform::Sine)
    osc.frequency.set_value(440.0_f32)

    gain = graph.create_gain
    graph.label_node(gain, "output")
    gain.gain.set_value_at_time(0.0_f32, 0.0)
    gain.gain.linear_ramp_to_value_at_time(peak, 0.006)
    gain.gain.linear_ramp_to_value_at_time(peak * 0.18_f32, 0.04)
    gain.gain.linear_ramp_to_value_at_time(peak * 0.025_f32, 0.075)
    gain.gain.linear_ramp_to_value_at_time(0.0_f32, 0.12)

    graph.connect(osc, gain)
    graph.connect(gain, graph.destination)
    Instrument.graph(graph, Note.from_midi(69))
  end

  private def self.configure_gm_envelope(gain : GainNode, program : UInt8) : Nil
    case program
    when 16_u8..23_u8
      gain.gain.linear_ramp_to_value_at_time(0.18_f32, 0.006)
      gain.gain.linear_ramp_to_value_at_time(0.06_f32, 0.20)
      gain.gain.linear_ramp_to_value_at_time(0.0_f32, 0.90)
    when 40_u8..55_u8
      gain.gain.linear_ramp_to_value_at_time(0.12_f32, 0.08)
      gain.gain.linear_ramp_to_value_at_time(0.10_f32, 0.35)
    when 56_u8..63_u8
      gain.gain.linear_ramp_to_value_at_time(0.16_f32, 0.018)
      gain.gain.linear_ramp_to_value_at_time(0.10_f32, 0.25)
    else
      gain.gain.linear_ramp_to_value_at_time(0.14_f32, 0.02)
      gain.gain.linear_ramp_to_value_at_time(0.08_f32, 0.25)
    end
  end

  # Binary parsing helpers shared across MIDI, MOD, and XM importers.
  module ImportBytes
    extend self

    def read_all(io : IO) : Bytes
      mem = IO::Memory.new
      IO.copy(io, mem)
      mem.to_slice
    end

    def be_u16(bytes : Bytes, offset : Int32) : UInt16
      if offset < 0 || offset + 2 > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "unexpected end of data")
      end
      (bytes[offset].to_u16 << 8) | bytes[offset + 1].to_u16
    end

    def be_u32(bytes : Bytes, offset : Int32) : UInt32
      if offset < 0 || offset + 4 > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "unexpected end of data")
      end
      (bytes[offset].to_u32 << 24) |
        (bytes[offset + 1].to_u32 << 16) |
        (bytes[offset + 2].to_u32 << 8) |
        bytes[offset + 3].to_u32
    end

    def le_u16(bytes : Bytes, offset : Int32) : UInt16
      if offset < 0 || offset + 2 > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "unexpected end of data")
      end
      bytes[offset].to_u16 | (bytes[offset + 1].to_u16 << 8)
    end

    def le_u32(bytes : Bytes, offset : Int32) : UInt32
      if offset < 0 || offset + 4 > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "unexpected end of data")
      end
      bytes[offset].to_u32 |
        (bytes[offset + 1].to_u32 << 8) |
        (bytes[offset + 2].to_u32 << 16) |
        (bytes[offset + 3].to_u32 << 24)
    end

    def le_i16(bytes : Bytes, offset : Int32) : Int16
      le_u16(bytes, offset).to_i16!
    end

    def trim_c_string(slice : Bytes) : String
      zero_idx = slice.index(0_u8) || slice.size
      String.new(slice[0, zero_idx], "UTF-8", invalid: :skip).strip
    end

    def hex_bytes(slice : Bytes) : String
      String.build(slice.size * 2) do |io|
        slice.each { |byte| io << sprintf("%02x", byte) }
      end
    end
  end
end
