module MelodyBay
  # Shared tracker models, period tables, and effect handlers for MOD and XM importers.
  module TrackerCommon
    extend self

    PAL_CLOCK_HZ = 7_093_789.2_f32

    MOD_PERIODS = {
      {1712_u16, 36_u8}, {1616_u16, 37_u8}, {1524_u16, 38_u8}, {1440_u16, 39_u8},
      {1356_u16, 40_u8}, {1280_u16, 41_u8}, {1208_u16, 42_u8}, {1140_u16, 43_u8},
      {1076_u16, 44_u8}, {1016_u16, 45_u8}, {960_u16, 46_u8}, {906_u16, 47_u8},
      {856_u16, 48_u8}, {808_u16, 49_u8}, {762_u16, 50_u8}, {720_u16, 51_u8},
      {678_u16, 52_u8}, {640_u16, 53_u8}, {604_u16, 54_u8}, {570_u16, 55_u8},
      {538_u16, 56_u8}, {508_u16, 57_u8}, {480_u16, 58_u8}, {453_u16, 59_u8},
      {428_u16, 60_u8}, {404_u16, 61_u8}, {381_u16, 62_u8}, {360_u16, 63_u8},
      {339_u16, 64_u8}, {320_u16, 65_u8}, {302_u16, 66_u8}, {285_u16, 67_u8},
      {269_u16, 68_u8}, {254_u16, 69_u8}, {240_u16, 70_u8}, {226_u16, 71_u8},
      {214_u16, 72_u8}, {202_u16, 73_u8}, {190_u16, 74_u8}, {180_u16, 75_u8},
      {170_u16, 76_u8}, {160_u16, 77_u8}, {151_u16, 78_u8}, {143_u16, 79_u8},
      {135_u16, 80_u8}, {127_u16, 81_u8}, {120_u16, 82_u8}, {113_u16, 83_u8},
    }

    class TrackerSample
      property name : String
      property length : Int32
      property? is_16_bit : Bool
      property volume : Float32
      property finetune_cents : Float32
      property loop_start : Int32
      property loop_len : Int32
      property? ping_pong_loop : Bool
      property data : Array(Float32)
      property relative_note : Int8
      property pan : Float32
      property envelope : SampleEnvelope?

      def initialize(
        @name : String,
        @length : Int32,
        @is_16_bit : Bool,
        @volume : Float32,
        @finetune_cents : Float32,
        @loop_start : Int32,
        @loop_len : Int32,
        @ping_pong_loop : Bool,
        @relative_note : Int8 = 0_i8,
        @pan : Float32 = 0.0_f32,
        @envelope : SampleEnvelope? = nil,
      )
        @data = [] of Float32
      end
    end

    struct XmInstrument
      getter keymap : Array(Int32)
      getter samples : Array(TrackerSample)

      def initialize(@keymap : Array(Int32), @samples : Array(TrackerSample))
      end
    end

    struct TrackerCell
      getter note : UInt8?
      getter period : UInt16?
      getter instrument : Int32
      getter volume : Float32?
      getter pan : Float32?
      getter effect : UInt8
      getter effect_param : UInt8
      getter? key_off : Bool

      def initialize(
        @note : UInt8?,
        @period : UInt16?,
        @instrument : Int32,
        @volume : Float32?,
        @pan : Float32?,
        @effect : UInt8,
        @effect_param : UInt8,
        @key_off : Bool,
      )
      end
    end

    class ActiveTrackerNote
      property start_index : UInt64
      getter instrument : Int32
      getter sample_slot : Int32
      getter sample_offset : Int32
      getter period : Float32?
      getter playback_rate_correction : Float32
      getter note : UInt8
      getter velocity : Float32

      def initialize(
        @start_index : UInt64,
        @instrument : Int32,
        @sample_slot : Int32,
        @sample_offset : Int32,
        @period : Float32?,
        @playback_rate_correction : Float32,
        @note : UInt8,
        @velocity : Float32,
      )
      end
    end

    class TrackerTiming
      property speed : Int32
      property bpm : Int32

      def initialize(@speed : Int32 = 6, @bpm : Int32 = 125)
      end

      def rows_per_minute : Float64
        Math.max(@bpm, 1).to_f64 * 24.0 / Math.max(@speed, 1).to_f64
      end
    end

    alias TrackKey = Tuple(Int32, Int32, Int32, Int32)

    def handle_tracker_effects(
      format : ImportedFormat,
      sequence : IndexedSequence,
      warnings : Array(ImportWarning),
      timing : TrackerTiming,
      row : UInt64,
      cell : TrackerCell,
    ) : Nil
      case cell.effect
      when 0x0f_u8
        return if cell.effect_param == 0_u8

        if cell.effect_param <= 32_u8
          timing.speed = Math.max(cell.effect_param.to_i, 1)
        else
          timing.bpm = Math.max(cell.effect_param.to_i, 1)
        end
        sequence.tempo_at(row, timing.bpm.to_f64)
      when 0x00_u8..0x0d_u8
        # Handled elsewhere
      when 0x0e_u8
        sub = cell.effect_param >> 4
        unless sub == 0x09_u8 || sub == 0x0c_u8 || sub == 0x0d_u8
          warnings << ImportWarning.unsupported_effect(format, sprintf("%x%02x", cell.effect, cell.effect_param))
        end
      else
        warnings << ImportWarning.unsupported_effect(format, sprintf("%x%02x", cell.effect, cell.effect_param))
      end
    end

    def pattern_break_row(param : UInt8) : Int32
      tens = Math.min((param >> 4).to_i, 9)
      ones = Math.min((param & 0x0f_u8).to_i, 9)
      tens * 10 + ones
    end

    def apply_cell_automation(
      track : IndexedTrack,
      row : UInt64,
      cell : TrackerCell,
      timing : TrackerTiming,
      rate_correction : Float32,
    ) : Nil
      if (rate_correction - 1.0_f32).abs > 0.0001_f32
        track.automation_at(row, "source.playbackRate", rate_correction)
      end

      if cell.effect == 0x00_u8 && cell.effect_param != 0_u8
        x = (cell.effect_param >> 4).to_i
        y = (cell.effect_param & 0x0f_u8).to_i
        speed = Math.max(timing.speed, 1)
        values = Array(Float32).new(speed) do |tick|
          semi = case tick % 3
                 when 1 then x
                 when 2 then y
                 else        0
                 end
          (2.0_f32 ** (semi.to_f32 / 12.0_f32)) * rate_correction
        end
        track.value_curve_at_index(row, "source.playbackRate", values, speed.to_u64)
        track.automation_at(row + speed.to_u64, "source.playbackRate", rate_correction)
      end

      if cell.effect == 0x08_u8
        track.automation_at(row, "pan", cell.effect_param.to_f32 / 127.5_f32 - 1.0_f32)
      end

      if pan = cell.pan
        track.automation_at(row, "pan", pan)
      end
    end

    def apply_mod_pitch_effects(
      tracks : Hash(TrackKey, IndexedTrack),
      active_notes : Hash(Int32, ActiveTrackerNote),
      channel_periods : Array(Float32?),
      channel : Int32,
      row : UInt64,
      cell : TrackerCell,
      timing : TrackerTiming,
    ) : Nil
      active = active_notes[channel]?
      return unless active

      track = tracks[{channel, active.instrument, active.sample_slot, active.sample_offset}]?
      base_period = active.period
      return unless track && base_period && base_period > 0.0_f32

      period = channel_periods[channel]? || base_period
      speed = Math.max(timing.speed, 1)
      values, final_period = compute_pitch_curve(cell, period, base_period, active.playback_rate_correction, speed)
      return unless values

      if {0x01_u8, 0x02_u8, 0x03_u8, 0x05_u8}.includes?(cell.effect)
        channel_periods[channel] = final_period
      end
      track.value_curve_at_index(row, "source.playbackRate", values, speed.to_u64)
    end

    private def compute_pitch_curve(
      cell : TrackerCell,
      start_period : Float32,
      base_period : Float32,
      correction : Float32,
      speed : Int32,
    ) : Tuple(Array(Float32)?, Float32)
      return {nil, start_period} if cell.effect_param == 0_u8

      case cell.effect
      when 0x01_u8          then pitch_slide_curve(start_period, base_period, correction, -cell.effect_param.to_f32, speed)
      when 0x02_u8          then pitch_slide_curve(start_period, base_period, correction, cell.effect_param.to_f32, speed)
      when 0x03_u8, 0x05_u8 then tone_porta_curve(cell, start_period, base_period, correction, speed)
      when 0x04_u8, 0x06_u8 then vibrato_curve(cell.effect_param, start_period, correction, speed)
      else                       {nil, start_period}
      end
    end

    private def pitch_slide_curve(
      start_period : Float32,
      base_period : Float32,
      correction : Float32,
      delta : Float32,
      speed : Int32,
    ) : Tuple(Array(Float32)?, Float32)
      period = start_period
      vals = Array(Float32).new(speed) do |tick|
        period = Math.max(period + delta, 1.0_f32) if tick > 0
        correction * base_period / period
      end
      {vals, period}
    end

    private def tone_porta_curve(
      cell : TrackerCell,
      start_period : Float32,
      base_period : Float32,
      correction : Float32,
      speed : Int32,
    ) : Tuple(Array(Float32)?, Float32)
      target_raw = cell.period
      return {nil, start_period} unless target_raw

      target = Math.max(target_raw.to_f32, 1.0_f32)
      slide = cell.effect_param.to_f32
      period = start_period
      vals = Array(Float32).new(speed) do |tick|
        period = slide_period_toward(period, target, slide) if tick > 0
        correction * base_period / period
      end
      {vals, period}
    end

    private def vibrato_curve(
      param : UInt8,
      start_period : Float32,
      correction : Float32,
      speed : Int32,
    ) : Tuple(Array(Float32)?, Float32)
      rate = Math.max((param >> 4).to_f32, 1.0_f32)
      depth = (param & 0x0f_u8).to_f32 / 64.0_f32
      vals = Array(Float32).new(speed) do |tick|
        phase = (tick.to_f32 * rate / 32.0_f32) * TAU_F32
        correction * (2.0_f32 ** (Math.sin(phase) * depth / 12.0_f32))
      end
      {vals, start_period}
    end

    private def slide_period_toward(current : Float32, target : Float32, slide : Float32) : Float32
      if current > target
        Math.max(current - slide, target)
      elsif current < target
        Math.min(current + slide, target)
      else
        current
      end
    end

    def apply_mod_retrigger(
      tracks : Hash(TrackKey, IndexedTrack),
      active_notes : Hash(Int32, ActiveTrackerNote),
      channel : Int32,
      row_tick : UInt64,
      cell : TrackerCell,
      timing : TrackerTiming,
    ) : Nil
      return unless cell.effect == 0x0e_u8 && (cell.effect_param >> 4) == 0x09_u8

      interval = (cell.effect_param & 0x0f_u8).to_i
      return if interval <= 0

      speed = Math.max(timing.speed, 1)
      retrig = interval
      while retrig < speed
        active = active_notes[channel]?
        return unless active

        tick = row_tick + retrig.to_u64
        if tick > active.start_index
          if track = tracks[{channel, active.instrument, active.sample_slot, active.sample_offset}]?
            dur = Math.max(tick - active.start_index, 1_u64)
            track.note_with_velocity(active.start_index, Note.from_midi(active.note), dur, Velocity.new(active.velocity))
            active.start_index = tick
          end
        end
        retrig += interval
      end
    end

    def mod_note_delay_ticks(cell : TrackerCell, timing : TrackerTiming) : UInt64
      return 0_u64 unless cell.effect == 0x0e_u8 && (cell.effect_param >> 4) == 0x0d_u8

      ticks = (cell.effect_param & 0x0f_u8).to_i
      Math.min(ticks, Math.max(timing.speed - 1, 0)).to_u64
    end

    def apply_volume_effects(
      tracks : Hash(TrackKey, IndexedTrack),
      active_notes : Hash(Int32, ActiveTrackerNote),
      channel_volumes : Array(Float32),
      channel : Int32,
      row : UInt64,
      cell : TrackerCell,
      timing : TrackerTiming,
      mix_gain : Float32,
    ) : Nil
      return if channel < 0 || channel >= channel_volumes.size

      speed = Math.max(timing.speed, 1)
      mg = mix_gain.clamp(0.0_f32, 1.0_f32)
      active = active_notes[channel]?
      track = active ? tracks[{channel, active.instrument, active.sample_slot, active.sample_offset}]? : nil

      if cell.effect == 0x0c_u8
        vol = Math.min(cell.effect_param, 64_u8).to_f32 / 64.0_f32
        channel_volumes[channel] = vol
        track.automation_at(row, "channel.gain", vol * mg) if track
      elsif cell.effect == 0x0a_u8 && cell.effect_param != 0_u8
        apply_volume_slide(track, channel_volumes, channel, row, cell.effect_param, speed, mg)
      end
    end

    private def apply_volume_slide(
      track : IndexedTrack?,
      channel_volumes : Array(Float32),
      channel : Int32,
      row : UInt64,
      param : UInt8,
      speed : Int32,
      mix_gain : Float32,
    ) : Nil
      up = (param >> 4).to_i
      down = (param & 0x0f_u8).to_i
      slide = up > 0 ? (up.to_f32 / 64.0_f32) : -(down.to_f32 / 64.0_f32)
      tick_vol = channel_volumes[channel]
      values = Array(Float32).new(speed) do |tick|
        tick_vol = (tick_vol + slide).clamp(0.0_f32, 1.0_f32) if tick > 0
        tick_vol * mix_gain
      end
      channel_volumes[channel] = tick_vol
      track.value_curve_at_index(row, "channel.gain", values, speed.to_u64) if track
    end

    def close_channel_note(
      tracks : Hash(TrackKey, IndexedTrack),
      active_notes : Hash(Int32, ActiveTrackerNote),
      channel : Int32,
      end_index : UInt64,
    ) : Nil
      active = active_notes.delete(channel)
      return unless active

      if track = tracks[{channel, active.instrument, active.sample_slot, active.sample_offset}]?
        dur = end_index > active.start_index ? (end_index - active.start_index) : 1_u64
        track.note_with_velocity(active.start_index, Note.from_midi(active.note), dur, Velocity.new(active.velocity))
      end
    end

    def close_all_notes(
      tracks : Hash(TrackKey, IndexedTrack),
      active_notes : Hash(Int32, ActiveTrackerNote),
      end_index : UInt64,
    ) : Nil
      active_notes.keys.each { |channel| close_channel_note(tracks, active_notes, channel, end_index) }
    end

    def tracker_instrument(
      sample : TrackerSample,
      pan_override : Float32?,
      mix_gain : Float32,
      sample_offset : Int32,
    ) : Instrument
      data = sample_data_from_offset(sample, sample_offset)
      buf = if data.empty?
              AudioBuffer.from_mono(8_363, [0.0_f32])
            else
              AudioBuffer.from_mono(8_363, data)
            end
      root_midi = (60 - sample.relative_note.to_i).clamp(0, 127)
      root = Note.from_midi(root_midi)
      vol = sample.volume * mix_gain.clamp(0.0_f32, 1.0_f32)
      inst = Instrument.sample(
        buf,
        root,
        finetune_cents: -sample.finetune_cents,
        volume: vol,
        pan: pan_override || sample.pan,
        envelope: sample.envelope
      )
      if sample_offset == 0 && sample.loop_len > 0 &&
         sample.loop_start < sample.data.size &&
         sample.loop_start + sample.loop_len <= sample.data.size
        inst.with_loop_range(
          sample.loop_start.to_f64 / 8_363.0,
          (sample.loop_start + sample.loop_len).to_f64 / 8_363.0
        )
      end
      inst
    end

    def sample_offset_frames(cell : TrackerCell, sample : TrackerSample) : Int32
      return 0 if cell.effect != 0x09_u8 || cell.effect_param == 0_u8

      byte_offset = cell.effect_param.to_i * 256
      frame_offset = sample.is_16_bit? ? (byte_offset // 2) : byte_offset
      Math.min(frame_offset, sample.data.size)
    end

    def sample_data_from_offset(sample : TrackerSample, offset : Int32) : Array(Float32)
      return sample.data.dup if offset == 0
      return sample.data[offset..] if offset < sample.data.size

      [] of Float32
    end

    def expand_ping_pong_loop(sample : TrackerSample) : Nil
      return unless sample.ping_pong_loop? && sample.loop_len > 2

      loop_end = sample.loop_start + sample.loop_len
      return if sample.loop_start >= sample.data.size || loop_end > sample.data.size

      reverse = sample.data[(sample.loop_start + 1)...(loop_end - 1)].reverse
      sample.data = sample.data[0...loop_end] + reverse
      sample.loop_len = sample.data.size - sample.loop_start
      sample.length = sample.data.size
      sample.ping_pong_loop = false
    end

    def mix_gain(channels : Int32) : Float32
      channels <= 0 ? 1.0_f32 : Math.min(1.6_f32 / channels.to_f32, 1.0_f32)
    end

    def mod_channel_pan(channel : Int32) : Float32
      case channel % 4
      when 0, 3 then -1.0_f32
      else           1.0_f32
      end
    end

    def xm_channel_pan(channel : Int32, sample : TrackerSample) : Float32?
      sample.pan.abs <= 0.01_f32 ? mod_channel_pan(channel) : nil
    end

    def mod_period_to_midi(period : UInt16) : UInt8?
      return if period == 0_u16

      best_note = 60_u8
      best_diff = UInt16::MAX
      MOD_PERIODS.each do |(cand, note)|
        diff = cand >= period ? (cand - period) : (period - cand)
        if diff < best_diff
          best_diff = diff
          best_note = note
        end
      end
      best_note
    end

    def mod_playback_rate_correction(note : UInt8?, period : UInt16?) : Float32
      return 1.0_f32 unless note && period && period > 0_u16

      exact_rate = (PAL_CLOCK_HZ / (period.to_f32 * 2.0_f32)) / 8_363.0_f32
      midi_rate = Note.from_midi(note).frequency / Note.from_midi(60).frequency
      return 1.0_f32 if !exact_rate.finite? || !midi_rate.finite? || midi_rate <= 0.0_f32

      exact_rate / midi_rate
    end

    def xm_note_to_midi(note : UInt8) : UInt8?
      (1_u8..96_u8).includes?(note) ? (note + 11_u8) : nil
    end

    def xm_volume_to_velocity(vol : UInt8) : Float32?
      (0x10_u8..0x50_u8).includes?(vol) ? ((vol - 0x10_u8).to_f32 / 64.0_f32) : nil
    end

    def xm_volume_to_pan(vol : UInt8) : Float32?
      (0xc0_u8..0xcf_u8).includes?(vol) ? ((vol - 0xc0_u8).to_f32 / 7.5_f32 - 1.0_f32) : nil
    end
  end
end
