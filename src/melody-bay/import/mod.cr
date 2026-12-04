module MelodyBay
  # ProTracker / multi-channel MOD module importer.
  module ModImport
    extend self

    private struct ModHeaderInfo
      getter sample_count : Int32
      getter channels : Int32
      getter order_offset : Int32
      getter signature_len : Int32

      def initialize(@sample_count : Int32, @channels : Int32, @order_offset : Int32, @signature_len : Int32)
      end
    end

    private class PlaybackState
      getter sequence : IndexedSequence
      getter tracks : Hash(TrackerCommon::TrackKey, IndexedTrack)
      getter active_notes : Hash(Int32, TrackerCommon::ActiveTrackerNote)
      getter channel_instruments : Array(Int32)
      getter channel_volumes : Array(Float32)
      getter channel_periods : Array(Float32?)
      getter warnings : Array(ImportWarning)
      getter timing : TrackerCommon::TrackerTiming
      getter mix_gain : Float32
      property output_tick : UInt64 = 0_u64

      def initialize(title : String, channels : Int32)
        @timing = TrackerCommon::TrackerTiming.new(6, 125)
        @sequence = IndexedSequence.new(24).with_title(title)
        @sequence.tempo_at(0_u64, @timing.bpm.to_f64)
        @tracks = {} of TrackerCommon::TrackKey => IndexedTrack
        @active_notes = {} of Int32 => TrackerCommon::ActiveTrackerNote
        @channel_instruments = Array(Int32).new(channels, 0)
        @channel_volumes = Array(Float32).new(channels, 1.0_f32)
        @channel_periods = Array(Float32?).new(channels, nil)
        @warnings = [] of ImportWarning
        @mix_gain = TrackerCommon.mix_gain(channels)
      end
    end

    def from_io(io : IO) : ImportedSong
      from_bytes(ImportBytes.read_all(io))
    end

    def from_bytes(bytes : Bytes) : ImportedSong
      if bytes.size < 600
        raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MOD header")
      end

      header = detect_header(bytes)
      title = ImportBytes.trim_c_string(bytes[0, 20])
      samples = parse_sample_headers(bytes, header.sample_count)

      song_len = bytes[header.order_offset].to_i.clamp(1, 128)
      orders_start = header.order_offset + 2
      orders_end = orders_start + 128
      if orders_end > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MOD order table")
      end
      orders = bytes[orders_start, 128]

      max_pattern = 0
      song_len.times do |i|
        ord = orders[i].to_i
        max_pattern = ord if ord > max_pattern
      end
      pattern_count = song_len > 0 ? (max_pattern + 1) : 0
      pattern_bytes = 64 * header.channels * 4
      patterns_start = orders_end + header.signature_len
      samples_start = patterns_start + pattern_count * pattern_bytes
      if samples_start > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MOD pattern data")
      end

      load_sample_data!(bytes, samples_start, samples)

      state = PlaybackState.new(title, header.channels)
      walk_patterns(bytes, orders, song_len, patterns_start, pattern_bytes, header.channels, samples, state)
      TrackerCommon.close_all_notes(state.tracks, state.active_notes, state.output_tick)
      finalize_tracks(state)

      ImportedSong.new(state.sequence, ImportedFormat::Mod, state.sequence.metadata, state.warnings)
    end

    private def detect_header(bytes : Bytes) : ModHeaderInfo
      return ModHeaderInfo.new(15, 4, 470, 0) if bytes.size < 1_084

      tag = bytes[1080, 4]
      channels = detect_31_sample_channels(tag)
      channels ? ModHeaderInfo.new(31, channels, 950, 4) : ModHeaderInfo.new(15, 4, 470, 0)
    end

    private def detect_31_sample_channels(tag : Bytes) : Int32?
      return 4 if tag == "M.K.".to_slice || tag == "M!K!".to_slice || tag == "4CHN".to_slice || tag == "FLT4".to_slice
      return (tag[0] - '0'.ord).to_i if tag[1, 3] == "CHN".to_slice && tag[0].chr.ascii_number?

      if tag[0].chr.ascii_number? && tag[1].chr.ascii_number? && tag[2, 2] == "CH".to_slice
        Math.max((tag[0] - '0'.ord).to_i * 10 + (tag[1] - '0'.ord).to_i, 1)
      end
    end

    private def parse_sample_headers(bytes : Bytes, count : Int32) : Array(TrackerCommon::TrackerSample)
      samples = Array(TrackerCommon::TrackerSample).new(count)
      cursor = 20
      count.times do
        name = ImportBytes.trim_c_string(bytes[cursor, 22])
        length = ImportBytes.be_u16(bytes, cursor + 22).to_i * 2
        raw_ft = (bytes[cursor + 24] & 0x0f_u8).to_i
        ft = raw_ft >= 8 ? (raw_ft - 16) : raw_ft
        vol = Math.min(bytes[cursor + 25], 64_u8).to_f32 / 64.0_f32
        loop_start = ImportBytes.be_u16(bytes, cursor + 26).to_i * 2
        raw_loop_len = ImportBytes.be_u16(bytes, cursor + 28).to_i * 2
        loop_len = raw_loop_len > 2 ? raw_loop_len : 0

        samples << TrackerCommon::TrackerSample.new(
          name: name,
          length: length,
          is_16_bit: false,
          volume: vol,
          finetune_cents: ft.to_f32 * 100.0_f32 / 8.0_f32,
          loop_start: loop_start,
          loop_len: loop_len,
          ping_pong_loop: false
        )
        cursor += 30
      end
      samples
    end

    private def load_sample_data!(
      bytes : Bytes,
      samples_start : Int32,
      samples : Array(TrackerCommon::TrackerSample),
    ) : Nil
      cursor = samples_start
      samples.each do |sample|
        if cursor + sample.length > bytes.size
          raise ImportError.new(ImportError::Kind::MalformedSampleData, "truncated MOD sample data")
        end
        sample.data = Array(Float32).new(sample.length) do |i|
          bytes[cursor + i].to_i8!.to_f32 / 128.0_f32
        end
        cursor += sample.length
      end
    end

    private def walk_patterns(
      bytes : Bytes,
      orders : Bytes,
      song_len : Int32,
      patterns_start : Int32,
      pattern_bytes : Int32,
      channels : Int32,
      samples : Array(TrackerCommon::TrackerSample),
      state : PlaybackState,
    ) : Nil
      order_index = 0
      row_start = 0
      flow_guard = 0
      max_guard = Math.max(song_len * 256, 1)

      while order_index < song_len && flow_guard < max_guard
        flow_guard += 1
        pat_offset = patterns_start + orders[order_index].to_i * pattern_bytes
        next_order = order_index + 1
        next_row_start = 0
        flow_changed = false

        (row_start...64).each do |row|
          global_tick = state.output_tick
          channels.times do |channel|
            cell_off = pat_offset + (row * channels + channel) * 4
            cell = parse_cell(bytes[cell_off, 4])
            if cell.effect == 0x0b_u8
              next_order = cell.effect_param.to_i
              next_row_start = 0
              flow_changed = true
            elsif cell.effect == 0x0d_u8
              next_order = order_index + 1
              next_row_start = TrackerCommon.pattern_break_row(cell.effect_param)
              flow_changed = true
            end
            process_cell(channel, cell, global_tick, samples, state)
          end
          state.output_tick += Math.max(state.timing.speed, 1).to_u64
          break if flow_changed
        end

        order_index = next_order
        row_start = Math.min(next_row_start, 63)
      end
    end

    private def process_cell(
      ch : Int32,
      cell : TrackerCommon::TrackerCell,
      global_tick : UInt64,
      samples : Array(TrackerCommon::TrackerSample),
      state : PlaybackState,
    ) : Nil
      TrackerCommon.handle_tracker_effects(
        ImportedFormat::Mod, state.sequence, state.warnings, state.timing, global_tick, cell
      )
      TrackerCommon.close_channel_note(state.tracks, state.active_notes, ch, global_tick) if cell.key_off?
      state.channel_instruments[ch] = cell.instrument if cell.instrument > 0

      note = cell.note
      tone_porta = (cell.effect == 0x03_u8 || cell.effect == 0x05_u8) && !note.nil?
      if note.nil? || (tone_porta && state.active_notes.has_key?(ch))
        apply_ongoing_effects(ch, cell, global_tick, state)
        return
      end

      trigger_note(ch, note, cell, global_tick, samples, state)
      apply_ongoing_effects(ch, cell, global_tick, state)
    end

    private def trigger_note(
      ch : Int32,
      note : UInt8,
      cell : TrackerCommon::TrackerCell,
      global_tick : UInt64,
      samples : Array(TrackerCommon::TrackerSample),
      state : PlaybackState,
    ) : Nil
      start_tick = global_tick + TrackerCommon.mod_note_delay_ticks(cell, state.timing)
      TrackerCommon.close_channel_note(state.tracks, state.active_notes, ch, start_tick)

      inst = cell.instrument > 0 ? cell.instrument : state.channel_instruments[ch]
      if inst == 0 || inst > samples.size
        state.warnings << ImportWarning.invalid_metadata("MOD note without valid instrument")
        return
      end

      sample = samples[inst - 1]
      sample_offset = TrackerCommon.sample_offset_frames(cell, sample)
      correction = TrackerCommon.mod_playback_rate_correction(cell.note, cell.period)
      key = {ch, inst, 0, sample_offset}
      track = state.tracks[key] ||= IndexedTrack.new(
        TrackerCommon.tracker_instrument(sample, TrackerCommon.mod_channel_pan(ch), state.mix_gain, sample_offset)
      )
      TrackerCommon.apply_cell_automation(track, start_tick, cell, state.timing, correction)

      vol = cell.volume || sample.volume
      state.active_notes[ch] = TrackerCommon::ActiveTrackerNote.new(
        start_tick, inst, 0, sample_offset, cell.period.try(&.to_f32), correction, note, vol
      )
      if p = cell.period
        state.channel_periods[ch] = p.to_f32
      end
      state.channel_volumes[ch] = vol
    end

    private def apply_ongoing_effects(
      ch : Int32,
      cell : TrackerCommon::TrackerCell,
      global_tick : UInt64,
      state : PlaybackState,
    ) : Nil
      TrackerCommon.apply_volume_effects(
        state.tracks, state.active_notes, state.channel_volumes, ch, global_tick, cell, state.timing, state.mix_gain
      )
      TrackerCommon.apply_mod_pitch_effects(
        state.tracks, state.active_notes, state.channel_periods, ch, global_tick, cell, state.timing
      )
      TrackerCommon.apply_mod_retrigger(state.tracks, state.active_notes, ch, global_tick, cell, state.timing)
    end

    private def parse_cell(slice : Bytes) : TrackerCommon::TrackerCell
      period = ((slice[0] & 0x0f_u8).to_u16 << 8) | slice[1].to_u16
      inst = (slice[0] & 0xf0_u8).to_i | (slice[2] >> 4).to_i
      effect = slice[2] & 0x0f_u8
      param = slice[3]
      TrackerCommon::TrackerCell.new(
        note: TrackerCommon.mod_period_to_midi(period),
        period: period > 0_u16 ? period : nil,
        instrument: inst,
        volume: nil,
        pan: nil,
        effect: effect,
        effect_param: param,
        key_off: effect == 0x0e_u8 && (param >> 4) == 0x0c_u8
      )
    end

    private def finalize_tracks(state : PlaybackState) : Nil
      state.tracks.each do |(ch, inst, _slot, offset), track|
        name = if offset == 0
                 sprintf("mod-ch%02d-inst%02d", ch + 1, inst)
               else
                 sprintf("mod-ch%02d-inst%02d-off%06d", ch + 1, inst, offset)
               end
        state.sequence.add_track(TrackId.named(name), track)
      end
    end
  end
end
