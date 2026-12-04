module MelodyBay
  # FastTracker II XM module importer.
  module XmImport
    extend self

    private class PlaybackState
      getter sequence : IndexedSequence
      getter tracks : Hash(TrackerCommon::TrackKey, IndexedTrack)
      getter active_notes : Hash(Int32, TrackerCommon::ActiveTrackerNote)
      getter channel_instruments : Array(Int32)
      getter channel_volumes : Array(Float32)
      getter warnings : Array(ImportWarning)
      getter timing : TrackerCommon::TrackerTiming
      getter mix_gain : Float32
      property output_tick : UInt64 = 0_u64

      def initialize(title : String, channels : Int32, speed : Int32, bpm : Int32)
        @timing = TrackerCommon::TrackerTiming.new(speed, bpm)
        @sequence = IndexedSequence.new(24).with_title(title)
        @sequence.tempo_at(0_u64, @timing.bpm.to_f64)
        @tracks = {} of TrackerCommon::TrackKey => IndexedTrack
        @active_notes = {} of Int32 => TrackerCommon::ActiveTrackerNote
        @channel_instruments = Array(Int32).new(channels, 0)
        @channel_volumes = Array(Float32).new(channels, 1.0_f32)
        @warnings = [] of ImportWarning
        @mix_gain = TrackerCommon.mix_gain(channels)
      end
    end

    def from_io(io : IO) : ImportedSong
      from_bytes(ImportBytes.read_all(io))
    end

    def from_bytes(bytes : Bytes) : ImportedSong
      if bytes.size < 80 || bytes[0, 17] != "Extended Module: ".to_slice || bytes[37] != 0x1a_u8
        raise ImportError.new(ImportError::Kind::InvalidFormat, "missing XM header")
      end

      title = ImportBytes.trim_c_string(bytes[17, 20])
      header_size = ImportBytes.le_u32(bytes, 60).to_i
      if header_size < 20 || 60 + header_size > bytes.size
        raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated XM song header")
      end

      song_len = Math.max(ImportBytes.le_u16(bytes, 64).to_i, 1)
      channels = Math.max(ImportBytes.le_u16(bytes, 68).to_i, 1)
      pattern_count = ImportBytes.le_u16(bytes, 70).to_i
      instrument_count = ImportBytes.le_u16(bytes, 72).to_i
      speed = Math.max(ImportBytes.le_u16(bytes, 76).to_i, 1)
      bpm = Math.max(ImportBytes.le_u16(bytes, 78).to_i, 1)
      env_tick_seconds = 2.5 / bpm.to_f64
      orders = bytes[80, 256]

      offset = 60 + header_size
      patterns, offset = parse_patterns(bytes, offset, pattern_count, channels)
      instruments = parse_instruments(bytes, offset, instrument_count, env_tick_seconds)

      state = PlaybackState.new(title, channels, speed, bpm)
      walk_patterns(orders, song_len, patterns, instruments, state)
      TrackerCommon.close_all_notes(state.tracks, state.active_notes, state.output_tick)
      finalize_tracks(state)

      ImportedSong.new(state.sequence, ImportedFormat::Xm, state.sequence.metadata, state.warnings)
    end

    private def parse_patterns(
      bytes : Bytes,
      start_offset : Int32,
      count : Int32,
      channels : Int32,
    ) : Tuple(Array(Array(Array(TrackerCommon::TrackerCell))), Int32)
      offset = start_offset
      patterns = Array(Array(Array(TrackerCommon::TrackerCell))).new(count)

      count.times do
        header_len = ImportBytes.le_u32(bytes, offset).to_i
        if header_len < 9 || offset + header_len > bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated XM pattern header")
        end
        rows = Math.max(ImportBytes.le_u16(bytes, offset + 5).to_i, 1)
        packed_len = ImportBytes.le_u16(bytes, offset + 7).to_i
        offset += header_len
        if offset + packed_len > bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated XM pattern data")
        end
        patterns << parse_pattern_rows(bytes[offset, packed_len], rows, channels)
        offset += packed_len
      end

      {patterns, offset}
    end

    private def parse_pattern_rows(
      data : Bytes,
      rows : Int32,
      channels : Int32,
    ) : Array(Array(TrackerCommon::TrackerCell))
      offset = 0
      Array(Array(TrackerCommon::TrackerCell)).new(rows) do
        Array(TrackerCommon::TrackerCell).new(channels) do
          cell, offset = parse_packed_cell(data, offset)
          cell
        end
      end
    end

    private def parse_packed_cell(data : Bytes, offset : Int32) : Tuple(TrackerCommon::TrackerCell, Int32)
      first, offset = read_pattern_u8(data, offset)
      if (first & 0x80_u8) != 0_u8
        note, offset = (first & 0x01_u8) != 0_u8 ? read_pattern_u8(data, offset) : {0_u8, offset}
        inst, offset = (first & 0x02_u8) != 0_u8 ? read_pattern_u8(data, offset) : {0_u8, offset}
        vol, offset = (first & 0x04_u8) != 0_u8 ? read_pattern_u8(data, offset) : {0_u8, offset}
        eff, offset = (first & 0x08_u8) != 0_u8 ? read_pattern_u8(data, offset) : {0_u8, offset}
        param, offset = (first & 0x10_u8) != 0_u8 ? read_pattern_u8(data, offset) : {0_u8, offset}
      else
        note = first
        inst, offset = read_pattern_u8(data, offset)
        vol, offset = read_pattern_u8(data, offset)
        eff, offset = read_pattern_u8(data, offset)
        param, offset = read_pattern_u8(data, offset)
      end

      cell = TrackerCommon::TrackerCell.new(
        note: TrackerCommon.xm_note_to_midi(note),
        period: nil,
        instrument: inst.to_i,
        volume: TrackerCommon.xm_volume_to_velocity(vol),
        pan: TrackerCommon.xm_volume_to_pan(vol),
        effect: eff,
        effect_param: param,
        key_off: note == 97_u8 || eff == 0x14_u8
      )
      {cell, offset}
    end

    private def read_pattern_u8(data : Bytes, offset : Int32) : Tuple(UInt8, Int32)
      return {0_u8, offset} if offset >= data.size

      {data[offset], offset + 1}
    end

    private def parse_instruments(
      bytes : Bytes,
      start_offset : Int32,
      count : Int32,
      env_tick_seconds : Float64,
    ) : Array(TrackerCommon::XmInstrument)
      offset = start_offset
      instruments = Array(TrackerCommon::XmInstrument).new(count)

      count.times do
        header_len = ImportBytes.le_u32(bytes, offset).to_i
        if header_len < 29 || offset + header_len > bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated XM instrument header")
        end

        header_end = offset + header_len
        sample_count = ImportBytes.le_u16(bytes, offset + 27).to_i
        sample_hdr_size = sample_count > 0 ? ImportBytes.le_u32(bytes, offset + 29).to_i : 0

        keymap = extract_keymap(bytes, offset, header_end, sample_count)
        envelope = extract_volume_envelope(bytes, offset, header_end, sample_count, env_tick_seconds)
        offset = header_end

        inst_samples, offset = parse_instrument_samples(bytes, offset, sample_count, sample_hdr_size, envelope)
        instruments << TrackerCommon::XmInstrument.new(keymap, inst_samples)
      end

      instruments
    end

    private def extract_keymap(bytes : Bytes, offset : Int32, header_end : Int32, sample_count : Int32) : Array(Int32)
      keymap = Array(Int32).new(96, 0)
      map_start = offset + 33
      if sample_count > 0 && map_start + 96 <= header_end
        96.times { |i| keymap[i] = bytes[map_start + i].to_i }
      end
      keymap
    end

    private def extract_volume_envelope(
      bytes : Bytes,
      offset : Int32,
      header_end : Int32,
      sample_count : Int32,
      env_tick_seconds : Float64,
    ) : SampleEnvelope?
      env_start = offset + 33 + 96
      counts_start = env_start + 96
      vol_type_off = counts_start + 8
      return unless sample_count > 0 && env_start + 48 <= header_end && vol_type_off < header_end
      return if (bytes[vol_type_off] & 0x01_u8) == 0_u8

      pt_count = Math.min(bytes[counts_start].to_i, 12)
      return if pt_count == 0

      tick_s = env_tick_seconds.finite? && env_tick_seconds > 0.0 ? env_tick_seconds : 0.02
      points = Array(Tuple(Float64, Float32)).new(pt_count) do |i|
        pt_off = env_start + i * 4
        x = ImportBytes.le_u16(bytes, pt_off).to_f64 * tick_s
        y = ImportBytes.le_u16(bytes, pt_off + 2).to_f32 / 64.0_f32
        {x, y}
      end
      SampleEnvelope.new(points)
    end

    private def parse_instrument_samples(
      bytes : Bytes,
      start_offset : Int32,
      sample_count : Int32,
      sample_hdr_size : Int32,
      envelope : SampleEnvelope?,
    ) : Tuple(Array(TrackerCommon::TrackerSample), Int32)
      offset = start_offset
      samples = Array(TrackerCommon::TrackerSample).new(sample_count)

      sample_count.times do
        if sample_hdr_size < 40 || offset + sample_hdr_size > bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated XM sample header")
        end
        length = ImportBytes.le_u32(bytes, offset).to_i
        loop_start = ImportBytes.le_u32(bytes, offset + 4).to_i
        loop_len = ImportBytes.le_u32(bytes, offset + 8).to_i
        vol = Math.min(bytes[offset + 12], 64_u8).to_f32 / 64.0_f32
        ft = bytes[offset + 13].to_i8!
        stype = bytes[offset + 14]
        is_16 = (stype & 0x10_u8) != 0_u8
        loop_type = stype & 0x03_u8
        pan = bytes[offset + 15].to_f32 / 127.5_f32 - 1.0_f32
        rel_note = bytes[offset + 16].to_i8!
        name_len = Math.min(22, sample_hdr_size - 18)
        name = ImportBytes.trim_c_string(bytes[offset + 18, name_len])

        samples << TrackerCommon::TrackerSample.new(
          name: name,
          length: length,
          is_16_bit: is_16,
          volume: vol,
          finetune_cents: ft.to_f32 * 100.0_f32 / 128.0_f32,
          loop_start: loop_start,
          loop_len: loop_type == 0_u8 ? 0 : loop_len,
          ping_pong_loop: loop_type == 0x02_u8,
          relative_note: rel_note,
          pan: pan,
          envelope: envelope
        )
        offset += sample_hdr_size
      end

      samples.each do |sample|
        offset = decode_sample_delta!(bytes, offset, sample)
      end

      {samples, offset}
    end

    private def decode_sample_delta!(
      bytes : Bytes,
      offset : Int32,
      sample : TrackerCommon::TrackerSample,
    ) : Int32
      end_offset = offset + sample.length
      if end_offset > bytes.size
        raise ImportError.new(ImportError::Kind::MalformedSampleData, "truncated XM sample data")
      end

      if sample.is_16_bit?
        if sample.length.odd?
          raise ImportError.new(ImportError::Kind::MalformedSampleData, "odd XM 16-bit sample byte length")
        end
        acc = 0_i16
        frames = sample.length // 2
        sample.data = Array(Float32).new(frames) do |i|
          delta = ImportBytes.le_i16(bytes, offset + i * 2)
          acc = acc &+ delta
          acc.to_f32 / 32_768.0_f32
        end
        sample.loop_start //= 2
        sample.loop_len //= 2
      else
        acc8 = 0_i8
        sample.data = Array(Float32).new(sample.length) do |i|
          acc8 = acc8 &+ bytes[offset + i].to_i8!
          acc8.to_f32 / 128.0_f32
        end
      end

      TrackerCommon.expand_ping_pong_loop(sample)
      end_offset
    end

    private def walk_patterns(
      orders : Bytes,
      song_len : Int32,
      patterns : Array(Array(Array(TrackerCommon::TrackerCell))),
      instruments : Array(TrackerCommon::XmInstrument),
      state : PlaybackState,
    ) : Nil
      order_index = 0
      row_start = 0
      flow_guard = 0
      max_guard = Math.max(song_len * 256, 1)

      while order_index < song_len && flow_guard < max_guard
        flow_guard += 1
        pat = patterns[orders[order_index].to_i]?
        unless pat
          state.warnings << ImportWarning.invalid_metadata("XM order references missing pattern")
          order_index += 1
          next
        end

        next_order = order_index + 1
        next_row_start = 0
        flow_changed = false

        (row_start...pat.size).each do |row_idx|
          global_tick = state.output_tick
          pat[row_idx].each_with_index do |cell, channel|
            if cell.effect == 0x0b_u8
              next_order = cell.effect_param.to_i
              next_row_start = 0
              flow_changed = true
            elsif cell.effect == 0x0d_u8
              next_order = order_index + 1
              next_row_start = TrackerCommon.pattern_break_row(cell.effect_param)
              flow_changed = true
            end
            process_cell(channel, cell, global_tick, instruments, state)
          end
          state.output_tick += Math.max(state.timing.speed, 1).to_u64
          break if flow_changed
        end

        order_index = next_order
        row_start = Math.min(next_row_start, 255)
      end
    end

    private def process_cell(
      ch : Int32,
      cell : TrackerCommon::TrackerCell,
      global_tick : UInt64,
      instruments : Array(TrackerCommon::XmInstrument),
      state : PlaybackState,
    ) : Nil
      TrackerCommon.handle_tracker_effects(
        ImportedFormat::Xm, state.sequence, state.warnings, state.timing, global_tick, cell
      )
      TrackerCommon.close_channel_note(state.tracks, state.active_notes, ch, global_tick) if cell.key_off?
      state.channel_instruments[ch] = cell.instrument if cell.instrument > 0

      note = cell.note
      unless note
        TrackerCommon.apply_volume_effects(
          state.tracks, state.active_notes, state.channel_volumes, ch, global_tick, cell, state.timing, state.mix_gain
        )
        return
      end

      trigger_note(ch, note, cell, global_tick, instruments, state)
      TrackerCommon.apply_volume_effects(
        state.tracks, state.active_notes, state.channel_volumes, ch, global_tick, cell, state.timing, state.mix_gain
      )
    end

    private def trigger_note(
      ch : Int32,
      note : UInt8,
      cell : TrackerCommon::TrackerCell,
      global_tick : UInt64,
      instruments : Array(TrackerCommon::XmInstrument),
      state : PlaybackState,
    ) : Nil
      TrackerCommon.close_channel_note(state.tracks, state.active_notes, ch, global_tick)

      inst_num = cell.instrument > 0 ? cell.instrument : state.channel_instruments[ch]
      if inst_num == 0 || inst_num > instruments.size
        state.warnings << ImportWarning.invalid_metadata("XM note without valid instrument")
        return
      end

      instrument = instruments[inst_num - 1]
      if instrument.samples.empty?
        raise ImportError.new(ImportError::Kind::MalformedSampleData, "XM instrument has no sample data")
      end

      key_idx = Math.min(Math.max(note.to_i - 12, 0), 95)
      slot = Math.min(instrument.keymap[key_idx], instrument.samples.size - 1)
      sample = instrument.samples[slot]
      sample_offset = TrackerCommon.sample_offset_frames(cell, sample)

      track_key = {ch, inst_num, slot, sample_offset}
      track = state.tracks[track_key] ||= IndexedTrack.new(
        TrackerCommon.tracker_instrument(
          sample,
          TrackerCommon.xm_channel_pan(ch, sample),
          state.mix_gain,
          sample_offset
        )
      )
      TrackerCommon.apply_cell_automation(track, global_tick, cell, state.timing, 1.0_f32)

      vol = cell.volume || sample.volume
      state.active_notes[ch] = TrackerCommon::ActiveTrackerNote.new(
        global_tick, inst_num, slot, sample_offset, nil, 1.0_f32, note, vol
      )
      state.channel_volumes[ch] = vol
    end

    private def finalize_tracks(state : PlaybackState) : Nil
      state.tracks.each do |(ch, inst, slot, offset), track|
        base = if slot == 0
                 sprintf("xm-ch%02d-inst%02d", ch + 1, inst)
               else
                 sprintf("xm-ch%02d-inst%02d-samp%02d", ch + 1, inst, slot + 1)
               end
        name = offset > 0 ? "#{base}#{sprintf("-off%06d", offset)}" : base
        state.sequence.add_track(TrackId.named(name), track)
      end
    end
  end
end
