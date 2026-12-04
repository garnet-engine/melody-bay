module MelodyBay
  # Standard MIDI File (SMF format 0, 1, and 2) importer.
  module MidiImport
    extend self

    private enum EventKind
      NoteOn
      NoteOff
      PolyPressure
      Program
      Controller
      ChannelPressure
      PitchBend
      Tempo
      TrackName
      Copyright
      Text
    end

    private struct MidiEvent
      getter tick : UInt64
      getter order : Int32
      getter kind : EventKind
      getter ch : UInt8
      getter data1 : Int32
      getter data2 : Int32
      getter text_kind : String
      getter text : String

      def initialize(
        @tick : UInt64,
        @order : Int32,
        @kind : EventKind,
        @ch : UInt8 = 0_u8,
        @data1 : Int32 = 0,
        @data2 : Int32 = 0,
        @text_kind : String = "",
        @text : String = "",
      )
      end
    end

    private struct ActiveNote
      getter start_tick : UInt64
      getter velocity : UInt8
      getter program : UInt8

      def initialize(@start_tick : UInt64, @velocity : UInt8, @program : UInt8)
      end
    end

    private class ImportState
      getter sequence : IndexedSequence
      getter warnings : Array(ImportWarning)
      getter programs : Array(UInt8)
      getter sustain : Array(Bool)
      getter rpn_msb : Array(UInt8?)
      getter rpn_lsb : Array(UInt8?)
      getter pitch_bend_range : Array(Float32)
      getter active : Hash(Tuple(UInt8, UInt8), Deque(ActiveNote))
      getter sustained : Hash(Tuple(UInt8, UInt8), Deque(ActiveNote))
      getter tracks_by_lane : Hash(Tuple(UInt8, UInt8, UInt8?), IndexedTrack)

      def initialize(ppq : Int32, @warnings : Array(ImportWarning))
        @sequence = IndexedSequence.new(ppq)
        @programs = Array(UInt8).new(16, 0_u8)
        @sustain = Array(Bool).new(16, false)
        @rpn_msb = Array(UInt8?).new(16, nil)
        @rpn_lsb = Array(UInt8?).new(16, nil)
        @pitch_bend_range = Array(Float32).new(16, 2.0_f32)
        @active = {} of Tuple(UInt8, UInt8) => Deque(ActiveNote)
        @sustained = {} of Tuple(UInt8, UInt8) => Deque(ActiveNote)
        @tracks_by_lane = {} of Tuple(UInt8, UInt8, UInt8?) => IndexedTrack
      end
    end

    private class TrackParser
      def initialize(@bytes : Bytes, @events : Array(MidiEvent), @order_ref : Pointer(Int32))
        @offset = 0
        @tick = 0_u64
        @running = nil.as(UInt8?)
      end

      def parse : Nil
        while @offset < @bytes.size
          @tick += read_var_len
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MIDI event") if @offset >= @bytes.size

          status = read_status
          dispatch_status(status)
        end
      end

      private def read_status : UInt8
        byte = @bytes[@offset]
        if byte < 0x80_u8
          prev = @running
          raise ImportError.new(ImportError::Kind::InvalidFormat, "MIDI running status without prior status") unless prev

          prev
        else
          @offset += 1
          @running = byte if byte < 0xf0_u8
          byte
        end
      end

      private def dispatch_status(status : UInt8) : Nil
        ch = status & 0x0f_u8
        if status < 0xf0_u8
          dispatch_channel_status(status & 0xf0_u8, ch)
        else
          dispatch_system_status(status)
        end
      end

      private def dispatch_channel_status(kind : UInt8, ch : UInt8) : Nil
        case kind
        when 0x80_u8
          note = read_u8
          _vel = read_u8
          push(EventKind::NoteOff, ch: ch, data1: note.to_i)
        when 0x90_u8
          note = read_u8
          vel = read_u8
          push(EventKind::NoteOn, ch: ch, data1: note.to_i, data2: vel.to_i)
        when 0xa0_u8
          _note = read_u8
          _pressure = read_u8
          push(EventKind::PolyPressure, ch: ch)
        when 0xb0_u8
          ctrl = read_u8
          val = read_u8
          push(EventKind::Controller, ch: ch, data1: ctrl.to_i, data2: val.to_i)
        when 0xc0_u8
          prog = read_u8
          push(EventKind::Program, ch: ch, data1: prog.to_i)
        when 0xd0_u8
          _pressure = read_u8
          push(EventKind::ChannelPressure, ch: ch)
        when 0xe0_u8
          lsb = read_u8.to_i
          msb = read_u8.to_i
          raw = (msb << 7) | lsb
          push(EventKind::PitchBend, ch: ch, data1: raw - 8192)
        else
          raise ImportError.new(ImportError::Kind::InvalidFormat, "unknown MIDI event status")
        end
      end

      private def dispatch_system_status(status : UInt8) : Nil
        case status
        when 0xff_u8
          parse_meta_event
        when 0xf0_u8, 0xf7_u8
          len = read_var_len.to_i
          if @offset + len > @bytes.size
            raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MIDI sysex event")
          end
          @offset += len
        else
          raise ImportError.new(ImportError::Kind::InvalidFormat, "unknown MIDI event status")
        end
      end

      private def parse_meta_event : Nil
        meta = read_u8
        len = read_var_len.to_i
        if @offset + len > @bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MIDI meta event")
        end
        data = @bytes[@offset, len]
        @offset += len
        emit_meta(meta, data)
      end

      private def emit_meta(meta : UInt8, data : Bytes) : Nil
        case meta
        when 0x51_u8
          return unless data.size == 3

          micros = (data[0].to_i << 16) | (data[1].to_i << 8) | data[2].to_i
          push(EventKind::Tempo, data1: micros)
        when 0x02_u8
          push(EventKind::Copyright, text: ImportBytes.trim_c_string(data))
        when 0x03_u8
          push(EventKind::TrackName, text: ImportBytes.trim_c_string(data))
        when 0x01_u8
          push(EventKind::Text, text_kind: "text", text: ImportBytes.trim_c_string(data))
        when 0x05_u8
          push(EventKind::Text, text_kind: "lyric", text: ImportBytes.trim_c_string(data))
        when 0x06_u8
          push(EventKind::Text, text_kind: "marker", text: ImportBytes.trim_c_string(data))
        when 0x07_u8
          push(EventKind::Text, text_kind: "cue", text: ImportBytes.trim_c_string(data))
        when 0x58_u8
          push(EventKind::Text, text_kind: "time-signature", text: ImportBytes.hex_bytes(data))
        when 0x59_u8
          push(EventKind::Text, text_kind: "key-signature", text: ImportBytes.hex_bytes(data))
        end
      end

      private def push(
        kind : EventKind,
        ch : UInt8 = 0_u8,
        data1 : Int32 = 0,
        data2 : Int32 = 0,
        text_kind : String = "",
        text : String = "",
      ) : Nil
        ord = @order_ref.value
        @order_ref.value = ord + 1
        @events << MidiEvent.new(@tick, ord, kind, ch, data1, data2, text_kind, text)
      end

      private def read_u8 : UInt8
        if @offset >= @bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "unexpected end of data")
        end
        val = @bytes[@offset]
        @offset += 1
        val
      end

      private def read_var_len : UInt64
        val = 0_u64
        4.times do
          byte = read_u8
          val = (val << 7) | (byte & 0x7f_u8).to_u64
          return val if (byte & 0x80_u8) == 0_u8
        end
        raise ImportError.new(ImportError::Kind::MalformedTiming, "invalid variable length value")
      end
    end

    def from_io(io : IO) : ImportedSong
      from_bytes(ImportBytes.read_all(io))
    end

    def from_bytes(bytes : Bytes) : ImportedSong
      if bytes.size < 14 || bytes[0, 4] != "MThd".to_slice
        raise ImportError.new(ImportError::Kind::InvalidFormat, "missing MIDI header")
      end

      header_len = ImportBytes.be_u32(bytes, 4).to_i
      if header_len < 6 || bytes.size < 8 + header_len
        raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MIDI header")
      end

      format = ImportBytes.be_u16(bytes, 8)
      track_count = ImportBytes.be_u16(bytes, 10).to_i
      division = ImportBytes.be_u16(bytes, 12)
      if format > 2_u16
        raise ImportError.new(
          ImportError::Kind::UnsupportedFormatFeature,
          "only MIDI format 0, 1, and 2 are supported"
        )
      end

      warnings = [] of ImportWarning
      ppq = resolve_ppq(division, format, warnings)
      events = parse_all_tracks(bytes, 8 + header_len, track_count)
      events.sort_by! { |event| {event.tick, event.order} }

      state = ImportState.new(ppq, warnings)
      events.each { |event| apply_event(state, event) }
      flush_open_notes(state)
      finalize_tracks(state)

      ImportedSong.new(state.sequence, ImportedFormat::Midi, state.sequence.metadata, state.warnings)
    end

    private def resolve_ppq(division : UInt16, format : UInt16, warnings : Array(ImportWarning)) : Int32
      ppq = if (division & 0x8000_u16) != 0_u16
              warnings << ImportWarning.approximated_timing(
                ImportedFormat::Midi,
                "SMPTE MIDI time division imported on a ticks-per-frame grid"
              )
              Math.max((division & 0x00ff_u16).to_i, 1)
            else
              Math.max(division.to_i, 1)
            end
      if format == 2_u16
        warnings << ImportWarning.approximated_timing(
          ImportedFormat::Midi,
          "MIDI format 2 independent sequence boundaries were flattened"
        )
      end
      ppq
    end

    private def parse_all_tracks(bytes : Bytes, start_offset : Int32, track_count : Int32) : Array(MidiEvent)
      offset = start_offset
      events = [] of MidiEvent
      order = 0

      track_count.times do
        if offset + 8 > bytes.size || bytes[offset, 4] != "MTrk".to_slice
          raise ImportError.new(ImportError::Kind::InvalidFormat, "missing MIDI track chunk")
        end
        len = ImportBytes.be_u32(bytes, offset + 4).to_i
        offset += 8
        if offset + len > bytes.size
          raise ImportError.new(ImportError::Kind::InvalidFormat, "truncated MIDI track")
        end
        TrackParser.new(bytes[offset, len], events, pointerof(order)).parse
        offset += len
      end

      events
    end

    private def apply_event(state : ImportState, ev : MidiEvent) : Nil
      case ev.kind
      when .tempo?
        raise ImportError.new(ImportError::Kind::MalformedTiming, "zero MIDI tempo") if ev.data1 <= 0
        state.sequence.tempo_at(ev.tick, 60_000_000.0 / ev.data1.to_f64)
      when .program?
        state.programs[ev.ch] = ev.data1.to_u8
      when .note_on?
        handle_note_on(state, ev)
      when .note_off?
        release_note(state, ev.ch, ev.data1.to_u8, ev.tick)
      when .controller?
        apply_controller(state, ev.ch, ev.data1.to_u8, ev.data2.to_u8, ev.tick)
      when .pitch_bend?
        semitones = ev.data1.to_f32 / 8192.0_f32 * state.pitch_bend_range[ev.ch]
        push_automation(state, ev.ch, state.programs[ev.ch], ev.tick, "playback_rate", 2.0_f32 ** (semitones / 12.0_f32))
      else
        apply_meta_or_pressure_event(state, ev)
      end
    end

    private def handle_note_on(state : ImportState, ev : MidiEvent) : Nil
      if ev.data2 > 0
        key = {ev.ch, ev.data1.to_u8}
        queue = state.active[key] ||= Deque(ActiveNote).new
        queue.push(ActiveNote.new(ev.tick, ev.data2.to_u8, state.programs[ev.ch]))
      else
        release_note(state, ev.ch, ev.data1.to_u8, ev.tick)
      end
    end

    private def apply_meta_or_pressure_event(state : ImportState, ev : MidiEvent) : Nil
      case ev.kind
      when .poly_pressure?
        state.warnings << ImportWarning.dropped_controller(ImportedFormat::Midi, "poly-pressure channel #{ev.ch + 1}")
      when .channel_pressure?
        state.warnings << ImportWarning.dropped_controller(ImportedFormat::Midi, "channel-pressure channel #{ev.ch + 1}")
      when .track_name?
        state.sequence.with_title(ev.text) if state.sequence.metadata.title.nil? && !ev.text.empty?
      when .copyright?
        state.sequence.with_composer(ev.text) if state.sequence.metadata.composer.nil? && !ev.text.empty?
      when .text?
        state.warnings << ImportWarning.unsupported_event(ImportedFormat::Midi, "#{ev.text_kind}: #{ev.text}")
      end
    end

    private def release_note(state : ImportState, ch : UInt8, note : UInt8, tick : UInt64) : Nil
      key = {ch, note}
      queue = state.active[key]?
      return if queue.nil? || queue.empty?

      note_state = queue.shift
      state.active.delete(key) if queue.empty?

      if state.sustain[ch]
        sus_queue = state.sustained[key] ||= Deque(ActiveNote).new
        sus_queue.push(note_state)
      else
        push_note(state, ch, note, note_state, tick)
      end
    end

    private def apply_controller(state : ImportState, ch : UInt8, ctrl : UInt8, val : UInt8, tick : UInt64) : Nil
      case ctrl
      when 64_u8
        handle_sustain(state, ch, val, tick)
      when 7_u8, 11_u8
        push_automation(state, ch, state.programs[ch], tick, "gain", val.to_f32 / 127.0_f32)
      when 10_u8
        push_automation(state, ch, state.programs[ch], tick, "pan", val.to_f32 / 63.5_f32 - 1.0_f32)
      when 100_u8
        state.rpn_lsb[ch] = val
      when 101_u8
        state.rpn_msb[ch] = val
      when 6_u8
        if state.rpn_msb[ch] == 0_u8 && state.rpn_lsb[ch] == 0_u8
          state.pitch_bend_range[ch] = val.to_f32
        else
          state.warnings << ImportWarning.dropped_controller(ImportedFormat::Midi, ctrl.to_s)
        end
      else
        state.warnings << ImportWarning.dropped_controller(ImportedFormat::Midi, ctrl.to_s)
      end
    end

    private def handle_sustain(state : ImportState, ch : UInt8, val : UInt8, tick : UInt64) : Nil
      was_down = state.sustain[ch]
      state.sustain[ch] = val >= 64_u8
      return unless was_down && val < 64_u8

      keys = state.sustained.keys.select { |key| key[0] == ch }
      keys.each do |key|
        if queue = state.sustained.delete(key)
          queue.each { |note_state| push_note(state, key[0], key[1], note_state, tick) }
        end
      end
    end

    private def push_note(
      state : ImportState,
      ch : UInt8,
      note : UInt8,
      ns : ActiveNote,
      end_tick : UInt64,
    ) : Nil
      drum = ch == 9_u8 ? note : nil
      key = {ch, ns.program, drum}
      track = state.tracks_by_lane[key] ||= IndexedTrack.new(
        drum ? MelodyBay.gm_drum(drum) : MelodyBay.gm_instrument(ns.program)
      )
      dur = end_tick > ns.start_tick ? (end_tick - ns.start_tick) : 1_u64
      track.note_with_velocity(ns.start_tick, Note.from_midi(note), dur, Velocity.new(ns.velocity.to_f32 / 127.0_f32))
    end

    private def push_automation(
      state : ImportState,
      ch : UInt8,
      program : UInt8,
      tick : UInt64,
      target : String,
      value : Float32,
    ) : Nil
      key = {ch, program, nil.as(UInt8?)}
      track = state.tracks_by_lane[key] ||= IndexedTrack.new(MelodyBay.gm_instrument(program))
      track.automation_at(tick, target, value)
    end

    private def flush_open_notes(state : ImportState) : Nil
      state.active.each do |(ch, note), queue|
        queue.each { |note_state| push_note(state, ch, note, note_state, note_state.start_tick + 1_u64) }
      end
      state.sustained.each do |(ch, note), queue|
        queue.each { |note_state| push_note(state, ch, note, note_state, note_state.start_tick + 1_u64) }
      end
    end

    private def finalize_tracks(state : ImportState) : Nil
      state.tracks_by_lane.each do |(ch, prog, drum), track|
        name = if d = drum
                 sprintf("midi-ch%02d-drum%03d", ch + 1, d)
               else
                 sprintf("midi-ch%02d-program%03d", ch + 1, prog)
               end
        state.sequence.add_track(TrackId.named(name), track)
      end
    end
  end
end
